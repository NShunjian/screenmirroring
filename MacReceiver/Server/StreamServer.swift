import Foundation
import CoreGraphics
import ImageIO
import Network
import AppKit

/// 监听本地端口，接受 iPhone 的画面流
///
/// 全局唯一实例（shared）：界面视图可能被 SwiftUI 重建，如果每个视图各建一个
/// 服务实例，就会出现两个监听器抢同一个端口、其中一个以 EADDRINUSE 失败，
/// 并让 macOS 停止把入站连接交给 App（手机表现为一直连不上）。
final class StreamServer: ObservableObject {
    static let shared = StreamServer()

    @Published private(set) var isRunning = false
    @Published private(set) var clients: [MirrorClient] = []
    /// 「只查状态」的探测连接（iPhone App 在系统广播模式下持有）
    ///
    /// 这类连接不上传画面，所以不在 `clients` 里；但它能改手机的系统音量
    /// （App 才有这个权限），是「电脑控制手机声音」的通道。
    @Published private(set) var probeClients: [MirrorClient] = []
    @Published var selectedID: UUID?
    /// 用于驱动界面重绘的节拍计数
    @Published private(set) var tick = 0
    /// 最近一次监听错误（界面据此给出可执行的提示）
    @Published private(set) var lastError: String?
    /// 画面旋转角度（0 / 90 / 180 / 270）
    ///
    /// 手机端每帧都在读方向、变化时也会重发 hello，但 `MirrorClient` 内部的
    /// 字段变化不会触发 SwiftUI 刷新，所以这里单独维护一份「界面上正在显示的
    /// 旋转角度」，方向一变就更新，画布随即重新布局。
    @Published private(set) var displayRotation: Int = 0
    /// 声音音量（0~1）
    @Published var audioVolume: Double = 0.8 {
        didSet { applyAudioSettings() }
    }
    /// 声音静音开关
    @Published var audioMuted: Bool = false {
        didSet { applyAudioSettings() }
    }
    /// 「把手机静音」开关（电脑端 ↔ 手机端共享的同一个状态）
    ///
    /// 手机才是权威（只有 App 能改系统音量），电脑端只是个控制器：
    /// 点开关会下发 `setPhoneMuted` 给手机，手机应用完再回报 `phoneMutedState`，
    /// 电脑端采纳回报值。所以两边的开关永远显示同一个状态。
    @Published private(set) var phoneMuted: Bool = false
    /// 手机上报的实际系统音量（0~1，只作显示用）
    @Published private(set) var phoneVolumeActual: Double = 1
    /// 手机系统里真正的静音状态
    ///
    /// 和 `phoneMuted`（两端的意图）不一定一致：
    /// iPhone App 在后台时改不动系统音量，这时要如实告诉用户。
    @Published private(set) var phoneMutedActual: Bool = false
    /// 最近一次发给手机的静音请求（用来识别过期的回报）
    private var lastSentPhoneMute: Bool?
    /// 最近一次给手机发指令的时间（用来识别过期的回报）
    private var lastPhoneCommandAt = Date.distantPast

    let port: UInt16 = Wire.port
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.screenmirroring.server")
    private let stateLock = NSLock()
    private var pingTimer: DispatchSourceTimer?
    private var tickTimer: DispatchSourceTimer?
    /// 调试用：自动静音/取消静音只做一次
    private var debugAudioToggled = false

    var selectedClient: MirrorClient? {
        guard let selectedID else { return clients.first }
        return clients.first { $0.id == selectedID } ?? clients.first
    }

    /// 画布实际显示的客户端：优先用「最近收到画面」的那个，
    /// 避免选中项没有画面时画布一直空着
    var displayClient: MirrorClient? {
        if let selected = selectedClient, selected.image != nil { return selected }
        let live = clients.filter { $0.image != nil }.max { $0.lastFrameAt < $1.lastFrameAt }
        return live ?? selectedClient
    }

    // MARK: - 启停

    func start() {
        // 幂等：加锁保证并发调用只创建一个监听器
        stateLock.lock()
        if listener != nil {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        applyDebugAudioToggleIfNeeded()
        applyDebugPhoneMuteIfNeeded()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: Wire.port)!) else {
            DispatchQueue.main.async { self.lastError = "无法创建监听器（端口 \(Wire.port)）" }
            return
        }
        listener.service = NWListener.Service(name: bonjourName, type: Wire.bonjourType)

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async {
                    self.isRunning = true
                    self.lastError = nil
                }
            case .failed(let error):
                NSLog("[投屏] 监听失败: \(error)")
                // 只影响自己这个监听器，不清空其它状态
                self.stateLock.lock()
                let isCurrent = self.listener === listener
                self.stateLock.unlock()
                DispatchQueue.main.async {
                    guard isCurrent else { return }
                    self.isRunning = false
                    self.lastError = Self.describe(error)
                }
            case .cancelled:
                DispatchQueue.main.async {
                    self.isRunning = false
                }
            default:
                break
            }
        }

        stateLock.lock()
        self.listener = listener
        stateLock.unlock()

        listener.start(queue: queue)
        startPingTimer()
        startTickTimer()
    }

    /// 把底层错误翻译成用户看得懂、能动手解决的话
    private static func describe(_ error: NWError) -> String {
        if case .posix(let code) = error {
            switch code {
            case .EADDRINUSE:
                return "端口 \(Wire.port) 已被占用：可能已经有一个「投屏接收器」在运行。请在 Dock 里彻底退出它再重试。"
            case .EACCES:
                return "没有权限监听端口 \(Wire.port)。"
            case .EADDRNOTAVAIL:
                return "当前网络不可用，无法监听端口。"
            default:
                return "监听失败（错误码 \(code.rawValue)）：\(error.localizedDescription)"
            }
        }
        return "监听失败：\(error.localizedDescription)"
    }

    func stop() {
        pingTimer?.cancel(); pingTimer = nil
        tickTimer?.cancel(); tickTimer = nil
        clients.forEach { $0.connection.cancel() }
        clients = []
        stateLock.lock()
        let old = listener
        listener = nil
        stateLock.unlock()
        old?.cancel()
        isRunning = false
    }

    /// 失败后重新拉起服务
    func restart() {
        stop()
        lastError = nil
        start()
    }

    /// 忽略当前错误提示
    func clearError() {
        lastError = nil
    }

    private var bonjourName: String {
        let host = ProcessInfo.processInfo.hostName
        return "投屏-\(host.replacingOccurrences(of: ".local", with: ""))"
    }

    // MARK: - 连接处理

    private func accept(_ connection: NWConnection) {
        let client = MirrorClient(connection: connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                // 记录对方的 IP，方便排查网络问题
                if let remote = connection.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    client.updatePeerAddress("\(host):\(port)")
                }
                NSLog("[投屏] 客户端接入：%@", client.peerAddress)
                DispatchQueue.main.async {
                    self?.clients.append(client)
                    if self?.selectedID == nil { self?.selectedID = client.id }
                    self?.syncDisplayRotation()
                    self?.applyAudioSettings()
                }
                self?.receiveLoop(on: connection, client: client)
            case .failed, .cancelled:
                NSLog("[投屏] 客户端断开：%@", client.peerAddress)
                DispatchQueue.main.async { self?.remove(client) }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func remove(_ client: MirrorClient) {
        // 断开后不再保留最后一帧：画布回到占位状态（背景仍是壁纸，不会黑屏）
        clients.removeAll { $0.id == client.id }
        probeClients.removeAll { $0.id == client.id }
        if selectedID == client.id { selectedID = clients.first?.id }
        // 音频也停掉，别让声音一直响
        client.audioPlayer.stop()
        syncDisplayRotation()
    }

    /// 把音量 / 静音设置同步给所有客户端
    private func applyAudioSettings() {
        for client in clients {
            client.audioPlayer.setVolume(Float(audioVolume))
            client.audioPlayer.setMuted(audioMuted)
        }
        // 电脑端自己改了音量/静音，也要告诉手机，手机上的控件才不会显示旧值
        broadcastComputerAudioState()
        applyDebugAudioToggleIfNeeded()
    }

    /// 请求手机切换静音状态
    ///
    /// 手机才是权威：它应用完（系统音量真的变了，或记下来等回前台）
    /// 会回报 `phoneMutedState`，电脑端采纳回报值。
    func requestPhoneMute(_ muted: Bool) {
        phoneMuted = muted
        lastSentPhoneMute = muted
        lastPhoneCommandAt = Date()
        sendPhoneMuteRequest(muted)
    }

    /// 采纳手机回报的静音状态
    ///
    /// 刚发出去的指令、手机回报回来的途中可能已经过期，
    /// 这类回报要丢掉，否则开关会来回跳。
    private func adoptPhoneMuted(_ muted: Bool) {
        guard muted != phoneMuted else { return }
        let recent = Date().timeIntervalSince(lastPhoneCommandAt) < 0.6
        // 和我们刚发的一致 → 是确认；很久没发过了 → 是手机那边自己改的
        guard muted == lastSentPhoneMute || !recent else { return }
        phoneMuted = muted
    }

    /// 下发「把手机静音」指令
    ///
    /// 两条通道都发：
    /// - 探测连接（系统广播模式下 App 持有）——App 才能改系统音量
    /// - 上传连接（App 内采集模式下 App 持有）
    ///
    /// 广播扩展自己也会收到，但它不认这个动作，静默忽略即可。
    private func sendPhoneMuteRequest(_ muted: Bool) {
        let targets = commandTargets
        for client in targets {
            sendPhoneMuteState(to: client, muted: muted)
        }
        NSLog("[投屏] 已请求「静音手机」：%@（接收方 %d 个）",
              muted ? "静音" : "取消静音", targets.count)
    }

    /// 只给一条连接下发「把手机静音」
    private func sendPhoneMuteState(to client: MirrorClient, muted: Bool) {
        var cmd = CmdPayload()
        cmd.action = "setPhoneMuted"
        cmd.muted = muted
        client.connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
    }

    /// 把电脑当前的播放状态（静音/音量）告诉某一条连接
    private func sendComputerAudioState(to client: MirrorClient) {
        var cmd = CmdPayload()
        cmd.action = "computerAudioState"
        cmd.muted = audioMuted
        cmd.volume = audioVolume
        client.connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
    }

    /// 把电脑当前的播放状态告诉所有连接
    private func broadcastComputerAudioState() {
        for client in commandTargets {
            sendComputerAudioState(to: client)
        }
    }

    /// 所有能接收控制指令的连接（探测连接 + 上传连接，按 id 去重）
    private var commandTargets: [MirrorClient] {
        var seen = Set<UUID>()
        var out: [MirrorClient] = []
        for client in probeClients + clients where seen.insert(client.id).inserted {
            out.append(client)
        }
        return out
    }

    /// 调试用：自动把「播放手机声音」静音一次再打开
    ///
    /// `SCREENMIRROR_DEBUG_AUDIO_TOGGLE=1` —— 用来验证开关来回切之后
    /// 播放队列还活着（以前静音会把队列喂死，再打开就没声音了）。
    private func applyDebugAudioToggleIfNeeded() {
        guard ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_AUDIO_TOGGLE"] != nil else { return }
        guard !debugAudioToggled else { return }
        debugAudioToggled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            self.audioMuted = true
            let player = self.clients.first?.audioPlayer
            NSLog("[投屏] 调试：已静音，渲染回调次数 = %d", player?.renders ?? 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            self.audioMuted = false
            let player = self.clients.first?.audioPlayer
            NSLog("[投屏] 调试：已取消静音，渲染回调次数 = %d，已收到 %d 段",
                  player?.renders ?? 0, player?.receivedChunks ?? 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 24) {
            let player = self.clients.first?.audioPlayer
            NSLog("[投屏] 调试：取消静音后 4 秒，渲染回调次数 = %d（应该在持续增加）",
                  player?.renders ?? 0)
        }
    }

    /// 调试用：自动把「静音手机」开关翻一次
    ///
    /// `SCREENMIRROR_DEBUG_PHONE_MUTE=秒` —— 到点把「静音手机」打开，
    /// 三秒后再关掉，用来验证「电脑 → 手机」这条指令链路确实发得出去。
    private func applyDebugPhoneMuteIfNeeded() {
        guard let text = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_PHONE_MUTE"],
              let delay = Double(text) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            self.requestPhoneMute(true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 3) {
            self.requestPhoneMute(false)
        }
    }

    /// 把「当前显示的客户端」的旋转角度同步到 @Published，供界面使用
    private func syncDisplayRotation() {
        let rotation = displayClient?.rotation ?? 0
        if rotation != displayRotation {
            displayRotation = rotation
        }
    }

    private func receiveLoop(on connection: NWConnection, client: MirrorClient) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let messages = client.decoder.append(data)
                for (type, payload) in messages {
                    self.handle(type: type, payload: payload, client: client)
                }
            }
            if error != nil {
                DispatchQueue.main.async { self.remove(client) }
                return
            }
            if isComplete {
                DispatchQueue.main.async { self.remove(client) }
                return
            }
            self.receiveLoop(on: connection, client: client)
        }
    }

    private func handle(type: WireType, payload: Data, client: MirrorClient) {
        switch type {
        case .hello:
            if let hello = try? JSONDecoder().decode(HelloPayload.self, from: payload) {
                client.updateHello(hello)
                // 手机横竖屏切换时手机端会重发 hello，这里把新方向同步给界面，
                // 画布随即按新方向重新布局。
                DispatchQueue.main.async {
                    self.syncDisplayRotation()
                }
                NSLog("[投屏] 客户端信息：%@，编码 %@，屏幕 %d×%d，方向 %d°",
                      hello.device, hello.codec, hello.portraitWidth, hello.portraitHeight, hello.orientation)
                DispatchQueue.main.async { self.tick += 1 }
                // 告诉手机电脑这边现在是什么声音状态，手机上的控件才不会显示旧值
                sendComputerAudioState(to: client)
                // 也把「静音手机」的当前状态告诉新连上来的手机
                sendPhoneMuteState(to: client, muted: phoneMuted)
            }
        case .frame:
            guard let image = Self.decodeJPEG(payload) else {
                client.countFailedFrame()
                NSLog("[投屏] JPEG 解码失败：%d 字节, 头部 %@", payload.count, payload.prefix(4).map { String(format: "%02x", $0) }.joined(separator: " "))
                // 排查用：把解不开的原始数据落盘
                if let dir = ProcessInfo.processInfo.environment["SCREENMIRROR_DUMP_DIR"] {
                    let url = URL(fileURLWithPath: dir).appendingPathComponent("bad-\(client.frameFailureCount).jpg")
                    try? payload.write(to: url)
                    NSLog("[投屏] 原始帧已保存：%@", url.path)
                }
                return
            }
            client.updateImage(image, byteCount: payload.count)
        case .videoConfig:
            guard let config = VideoConfigPayload.decode(payload) else {
                NSLog("[投屏] H.264 参数集解析失败：%d 字节", payload.count)
                client.countFailedFrame()
                return
            }
            if !client.updateVideoConfig(config) {
                client.countFailedFrame()
            } else {
                // 解码器刚建好，手里没有参考帧：让手机立刻补一个关键帧过来，
                // 不然只能干等下一个 IDR（最长两秒），中间是绿屏。
                requestKeyFrame(from: client)
            }
        case .videoFrame:
            client.handleVideoFrame(payload)
        case .audioConfig:
            guard let format = AudioFormatInfo.decode(payload) else {
                NSLog("[投屏] 音频参数解析失败：%d 字节", payload.count)
                return
            }
            client.updateAudioConfig(format)
            NSLog("[投屏] 收到音频参数：%.0f Hz / %d 声道 / %d 位",
                  format.sampleRate, format.channels, format.bitsPerChannel)
        case .audio:
            guard let chunk = AudioChunk.decode(payload) else {
                NSLog("[投屏] 音频数据解析失败：%d 字节", payload.count)
                return
            }
            client.handleAudioChunk(chunk)
        case .stats:
            if let stats = try? JSONDecoder().decode(StatsPayload.self, from: payload) {
                client.updateStats(stats)
            }
        case .cmd:
            if let cmd = try? JSONDecoder().decode(CmdPayload.self, from: payload) {
                handleCommand(cmd, from: client)
            }
        case .pong:
            if let ts = try? JSONDecoder().decode(TimestampPayload.self, from: payload) {
                let rtt = Date().timeIntervalSince1970 - ts.t
                client.updateLatency(rtt * 1000)
            }
        case .probe:
            // iPhone App 的「只查状态」连接：不上传画面，也不该出现在设备列表里。
            // 这里把它从列表里摘掉（单独放进 probeClients，那是「电脑控制手机声音」的通道），
            // 然后回答当前状态。
            if let query = try? JSONDecoder().decode(ProbeQueryPayload.self, from: payload) {
                DispatchQueue.main.async {
                    // 手机是权威：它报的状态就是最终状态
                    self.adoptPhoneMuted(query.muted)
                    self.phoneVolumeActual = query.volume
                    self.phoneMutedActual = query.actualMuted
                    // 要静音但手机还没真静音 → 说明指令没落地，如实告诉用户
                    if self.phoneMuted, !query.actualMuted {
                        NSLog("[投屏] 手机还没真静音（App 不在前台时，系统不采纳音量改动）")
                    }
                    // 手机报来的真实状态（前台/后台、有没有滑块、系统音量多少）
                    if let diagnostics = query.diagnostics {
                        NSLog("[投屏] 手机状态：%@", diagnostics)
                    }
                }
            }
            DispatchQueue.main.async {
                self.clients.removeAll { $0.id == client.id }
                if !self.probeClients.contains(where: { $0.id == client.id }) {
                    self.probeClients.append(client)
                }
                if self.selectedID == client.id { self.selectedID = self.clients.first?.id }
                self.syncDisplayRotation()
            }
            sendProbeAck(to: client)
        default:
            break
        }
    }

    /// 处理 iPhone 发来的控制指令（手机 → 电脑）
    private func handleCommand(_ cmd: CmdPayload, from client: MirrorClient) {
        switch cmd.action {
        case "snapshot":
            saveSnapshot(client)
        case "setComputerAudio":
            // 手机端在控制电脑自己的播放：静音 + 音量
            if let muted = cmd.muted, muted != audioMuted {
                audioMuted = muted
            }
            if let volume = cmd.volume {
                let target = max(0, min(1, volume))
                if abs(target - audioVolume) > 0.0001 {
                    audioVolume = target
                }
            }
            NSLog("[投屏] 手机端要求电脑：%@，音量 %.0f%%",
                  audioMuted ? "静音" : "播放", audioVolume * 100)
            // 回一句当前状态，手机上的控件立刻显示正确值
            sendComputerAudioState(to: client)
        case "phoneMutedState":
            // 手机回报自己的静音状态（手机是权威，直接采纳）
            if let muted = cmd.muted {
                DispatchQueue.main.async {
                    self.adoptPhoneMuted(muted)
                    if let actual = cmd.actualMuted {
                        self.phoneMutedActual = actual
                    }
                    // 要静音但手机还没真静音 → 指令没落地，如实告诉用户
                    if self.phoneMuted, !self.phoneMutedActual {
                        NSLog("[投屏] 手机还没真静音（App 不在前台时，系统不采纳音量改动）")
                    }
                    // 手机把自己改音量时的真实情况报过来，真机在后台时最需要这个
                    if let diagnostics = cmd.diagnostics {
                        NSLog("[投屏] 手机状态：%@", diagnostics)
                    }
                }
            }
        case "queryComputerAudio":
            sendComputerAudioState(to: client)
        case "stopBroadcast":
            // 手机 App 点了「停止投屏」：画面是广播扩展在上传，
            // App 自己没法喊停它，只能让电脑转告一声。
            DispatchQueue.main.async {
                self.stopBroadcastForPhone(from: client)
            }
        default:
            break
        }
    }

    /// 手机请求结束投屏
    ///
    /// 按 IP 找到同一台手机的广播连接（上传连接），把 `stop` 转过去；
    /// 扩展收到后会调用 `finishBroadcastWithError` 结束这次广播。
    private func stopBroadcastForPhone(from probeClient: MirrorClient) {
        let host = probeClient.peerHost
        let target = clients.first { $0.hasHello && $0.peerHost == host }
            ?? clients.first { $0.hasHello }
        guard let target else {
            NSLog("[投屏] 手机请求结束投屏，但没有找到它的广播连接")
            return
        }
        var cmd = CmdPayload()
        cmd.action = "stop"
        target.connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
        NSLog("[投屏] 已把「结束投屏」转给广播扩展（%@）", target.peerAddress)
    }

    /// 回答 iPhone 的状态查询
    private func sendProbeAck(to client: MirrorClient) {
        let target = displayClient
        var ack = ProbeAckPayload()
        ack.connected = target != nil
        ack.device = target?.deviceName ?? ""
        ack.live = target?.hasFreshFrame ?? false
        ack.ip = NetworkInfo.primaryAddress ?? ""
        ack.host = NetworkInfo.hostName
        // 顺带把电脑自己的播放状态带回去，手机上的「静音电脑」开关据此显示
        ack.computerMuted = audioMuted
        ack.computerVolume = audioVolume
        // 把测到的网络延迟也带回去，手机端界面能显示
        ack.latencyMs = target?.latencyMs ?? 0
        // 广播扩展是不是在跑：只有上传连接才会先发 hello，
        // App 的「只查状态」探测连接不会，所以不会把探测连接算进来。
        // 手机端靠这个判断「投屏到底开始没有」，不能让它自己瞎猜。
        ack.broadcasting = clients.contains { $0.hasHello }
        client.connection.send(
            content: Wire.encodeJSON(.probeAck, ack),
            completion: .contentProcessed { _ in }
        )
    }

    /// 把当前画面保存为 PNG（电脑端按钮或手机端指令触发）
    func saveSnapshot(_ client: MirrorClient? = nil) {
        let target = client ?? selectedClient
        guard let image = target?.image else {
            NSLog("[投屏] 截图失败：当前没有画面")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "投屏截图-\(formatter.string(from: Date())).png"
        let url = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
        do {
            try data.write(to: url)
            NSLog("[投屏] 截图已保存：%@", url.path)
        } catch {
            NSLog("[投屏] 截图保存失败：%@", error.localizedDescription)
        }
    }

    static func decodeJPEG(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    // MARK: - 控制指令

    /// 画质/帧率调整指令
    func sendQuality(fps: Int, maxWidth: Int, quality: Double) {
        guard let client = selectedClient else { return }
        var cmd = CmdPayload()
        cmd.action = "setQuality"
        cmd.fps = fps
        cmd.maxWidth = maxWidth
        cmd.quality = quality
        client.connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
    }

    func sendStop() {
        guard let client = selectedClient else { return }
        var cmd = CmdPayload()
        cmd.action = "stop"
        client.connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
    }

    /// 让手机端补发一个关键帧（IDR）
    ///
    /// 刚建好解码器时手里没有参考帧，收到的 P 帧会解成一片绿噪声。
    /// 要一个 IDR 过来，画面立刻就能出来。
    private func requestKeyFrame(from client: MirrorClient) {
        var cmd = CmdPayload()
        cmd.action = "requestKeyFrame"
        client.connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
        NSLog("[投屏] 已向手机端索要关键帧")
    }

    // MARK: - 定时任务

    private func startPingTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, let client = self.selectedClient else { return }
            var ts = TimestampPayload()
            ts.t = Date().timeIntervalSince1970
            client.connection.send(content: Wire.encodeJSON(.ping, ts), completion: .contentProcessed { _ in })
        }
        timer.resume()
        pingTimer = timer
    }

    private func startTickTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            DispatchQueue.main.async { self?.tick += 1 }
        }
        timer.resume()
        tickTimer = timer
    }
}
