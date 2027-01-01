import CoreImage
import CoreMedia
import Foundation
import ImageIO
import Network
import ReplayKit
import SwiftUI
import UIKit

// ============================================================================
//  投屏客户端（iPhone 端）
//
//  说明：XcodeGen 生成的工程目前只把 `iPhoneMirror/iPhoneMirrorApp.swift` 编进
//  iPhoneMirror 目标，新增的独立文件不会被自动加入编译。因此本目标的全部代码
//  集中在这一个文件里，用 MARK 分区组织；等工程重新生成（xcodegen generate）
//  之后即可按 MARK 拆成多个文件。
// ============================================================================

// MARK: - 入口

/// 投屏客户端入口
@main
struct ScreenMirrorApp: App {
    /// 全局状态模型
    @StateObject private var model = AppModel()
    /// App 前后台状态
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                // 扫码唤起：screenmirror://<host>:<port>
                .onOpenURL { url in
                    model.handle(url: url)
                }
                .onChange(of: scenePhase) { phase in
                    // 回到前台时把之前压下去的手机音量还回去（如果投屏已经结束）
                    if phase == .active {
                        model.handleAppForeground()
                    }
                }
        }
    }
}

// MARK: - 模式与参数

// MARK: - 状态模型

/// 投屏客户端的状态与操作
final class AppModel: ObservableObject {

    /// 界面提示
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var isError: Bool
    }

    // MARK: 对外状态

    @Published private(set) var services: [DiscoveredService] = []
    @Published private(set) var latencyMs: Double = 0
    @Published private(set) var broadcastRunning = false
    /// 正在结束广播（点了「停止投屏」但广播还没真的停下来）
    ///
    /// 广播是系统扩展在跑，它停下来要过一会儿：
    /// 电脑转达停止指令 → 扩展退出 → 连接断开 → 电脑回报「广播停了」。
    /// 这中间有零点几秒到几秒，界面必须马上有反馈，
    /// 否则用户点了按钮看着没反应，不知道到底停没停。
    @Published private(set) var broadcastStopping = false
    /// 本机是否支持屏幕录制（模拟器等环境为 false）
    @Published private(set) var recorderAvailable = false
    /// 接收端的状态答复（有没有 iPhone 接入、画面新不新鲜）
    @Published private(set) var probeStatus: ProbeAckPayload?
    /// 状态探测连接是否已经连上电脑
    @Published private(set) var probeConnected = false
    /// 最近连接过的电脑
    @Published private(set) var recentReceivers: [RecentReceiver] = []

    @Published var notice: Notice?
    @Published var manualHost = ""
    /// 投屏开始时自动把手机静音（策略开关，跟电脑端无关）
    @Published var autoMuteWhileMirroring = true
    /// 手机静音状态（和电脑端共享的同一个状态，手机是权威）
    ///
    /// 只有 iPhone 能真正改自己的系统音量，所以这个状态以手机为准：
    /// 电脑端的「静音手机」开关只是个控制器，改完由手机回报，两边显示的一致。
    @Published private(set) var phoneMuted: Bool = false
    /// 手机的系统音量是不是真的被压到 0 了
    ///
    /// 只认**系统实际输出音量**（`AVAudioSession.outputVolume`），
    /// 不拿「我们打算静音」当回事——不然静音没落地也会显示成已静音。
    @Published private(set) var phoneSystemMuted = false
    /// 我们正在改音量（改完之前不用把变化同步回共享状态）
    private var isApplyingVolume = false
    /// 静音是不是「投屏时自动静音」造成的（结束投屏时才自动恢复）
    private var phoneMutedByAuto = false
    /// 电脑端说的「广播有没有在跑」
    ///
    /// nil = 还没问过。App 自己只能靠「本机屏幕是不是被采集」来猜，
    /// 一旦切到后台这个判断就失灵了，所以以电脑端为准。
    private var macBroadcastRunning: Bool?
    /// 「结束投屏」的请求还没送出去（等探测连接重连后补发）
    private var pendingStopBroadcast = false
    /// 排查用：最近一次系统音量事件
    private var lastVolumeEvent = "无"
    /// 排查用：最近几次「静音意图」的变更原因
    private var intentChanges: [String] = []
    /// 正在处理系统音量事件（防止处理过程中读音量又触发一条通知，造成自我打断）
    private var isHandlingVolumeEvent = false
    /// 「静音电脑」开关（和电脑端共享的同一个状态，电脑是权威）
    @Published var computerMuted: Bool = false {
        didSet {
            guard !isSyncingComputerState else { return }
            sendComputerAudio(muted: computerMuted, volume: nil)
        }
    }
    /// 「电脑音量」（和电脑端共享的同一个状态，电脑是权威）
    @Published var computerVolume: Double = 0.8 {
        didSet {
            guard !isSyncingComputerState else { return }
            scheduleComputerVolumeSend()
        }
    }
    /// 采纳电脑回报的状态时不要又发回去，否则会来回打
    private var isSyncingComputerState = false
    /// 最近一次发给电脑的指令（用来识别过期的回报）
    private var lastSentComputerMuted: Bool?
    private var lastSentComputerVolume: Double?
    private var lastComputerCommandAt = Date.distantPast
    /// 调试用：让界面自动滚到「声音」卡片
    ///
    /// 自动化截图时用（`-focusaudio`），正常启动不受影响。
    @Published var focusAudioCard = false
    /// 广播图标的点击是否已经交给系统选择器自己处理
    ///
    /// 我们自己叠的图标盖在系统选择器上面，正常的点法走我们自己的手势；
    /// 万一系统选择器内部结构变了、程序化拉起失败（`onTriggerFailed`），
    /// 就把叠层变回「不接收触摸」，让用户的下一次点击直接落到系统选择器上。
    @Published var pickerFallbackMode = false
    /// 调试用：连上电脑后自动发一条声音控制指令（`-audiotest`）
    @Published private(set) var debugAudioTest = false

    /// 与界面上的系统广播选择器共享
    let pickerCoordinator = BroadcastPickerCoordinator()
    /// 系统音量控制（投屏时让手机别出声）
    let systemVolume = SystemVolumeController()

    /// 状态探测连接：系统广播模式下 App 不持有上传连接，靠它问电脑的状态
    private let probe = ProbeClient()

    /// 「最近连接」在 UserDefaults 里的键
    private static let recentReceiversKey = "recentReceivers"

    // MARK: 内部状态

    private var discovery: ServiceDiscovery?
    /// 「静音了但广播没真开始」时用来回滚的定时器
    private var muteTimer: Timer?
    /// 「点了停止投屏但广播还没停下来」时的兜底提示定时器
    private var stopFeedbackTimer: Timer?
    /// 确认「广播真的结束了」再恢复音量的延时任务
    private var muteRestoreWork: DispatchWorkItem?
    /// 有没有真的见过广播在跑
    ///
    /// `UIScreen.isCaptured` 在「系统面板刚关」「扩展刚接管」这些时刻会短暂地返回 false，
    /// 只靠它判断会把刚压下去的静音白做一遍，所以要记住「确实见过广播在跑」这件事。
    private var everSawBroadcast = false
    /// 拖动「电脑音量」时合并发送用的定时器
    private var volumeSendTimer: Timer?

    init() {
        pickerCoordinator.onTriggerFailed = { [weak self] in
            // 程序化拉起失败 → 之后让点击直接落到系统选择器上
            self?.pickerFallbackMode = true
            self?.showNotice("请直接点击界面上的广播图标，在系统面板中选择「投屏广播」。", isError: false)
        }
        systemVolume.onMuteChanged = { [weak self] _ in
            // 我们的意图变了；系统是不是真的静音了，要看实际音量
            self?.refreshActualMuteState()
        }
        // 观察系统音量的真实变化（用户按音量键也会触发）
        systemVolume.onSystemVolumeChanged = { [weak self] value in
            self?.handleSystemVolumeChanged(value)
        }
        systemVolume.startObservingSystemVolume()
        refreshRecorderAvailability()
        logEmbeddedPlugins()
        startDiscovery()
        loadRecentReceivers()
        applyDebugLaunchArguments()

        probe.onStatus = { [weak self] ack in
            guard let self else { return }
            self.probeStatus = ack
            self.latencyMs = ack.latencyMs
            // 广播到底跑没跑，以电脑端为准（它能看到广播扩展的连接）
            // 对方是旧版本时没有这个字段，那就继续用本机的启发式判断
            if let broadcasting = ack.broadcasting {
                self.adoptBroadcastState(broadcasting)
            }
            // 顺带更新电脑端的实际播放状态（手机上的控件据此显示）
            self.adoptComputerState(muted: ack.computerMuted, volume: ack.computerVolume)
            if !ack.ip.isEmpty {
                let name = ack.host.isEmpty ? "电脑 \(ack.ip)" : ack.host
                self.rememberReceiver(host: ack.ip, name: name)
            }
        }
        probe.onConnectionChange = { [weak self] connected in
            self?.probeConnected = connected
            // 之前因为连接断了没送出去的「结束投屏」，重连上之后补发
            if connected, self?.pendingStopBroadcast == true {
                self?.pendingStopBroadcast = false
                var cmd = CmdPayload()
                cmd.action = "stopBroadcast"
                self?.probe.sendCommand(cmd)
                self?.showNotice("已重新连上电脑，结束投屏的请求已发出。", isError: false)
            }
            // 调试：验证「手机 → 电脑」这条声音控制链路
            if connected, self?.debugAudioTest == true {
                self?.runAudioCommandTest()
            }
        }
        // 探测包顺带报上手机当前的声音状态，电脑端的开关据此显示
        probe.stateProvider = { [weak self] in
            guard let self else { return ProbeQueryPayload() }
            // 上一轮没落地（刚被系统挂起过、或滑块还没准备好）→ 这里再试一次
            self.refreshActualMuteState()
            if self.phoneMuted != self.phoneSystemMuted {
                self.applyPhoneMuteToSystem()
            }
            let volume = Double(self.systemVolume.currentVolume)
            var query = ProbeQueryPayload()
            query.muted = self.phoneMuted
            query.actualMuted = volume <= 0.001
            query.volume = volume
            query.diagnostics = self.diagnosticsText
            return query
        }
        // 电脑端通过这条连接下发「静音手机」等指令
        probe.onCommand = { [weak self] cmd in
            self?.apply(cmd)
        }
    }

    /// 开始探测接收端状态
    ///
    /// 系统广播模式下画面由扩展独占上传，App 没有上传连接，
    /// 以前用户只能对着一个不动的界面猜现在到哪一步了。
    /// 这条「只查状态」的连接让界面能实时显示连接进度。
    private func startProbe() {
        // 已经开着就别重连：重连会打断正在进行的指令往返
        guard !probe.isActive else { return }
        // 优先用 Bonjour 发现的服务，否则用手动填过的地址
        if let service = services.first {
            probe.start(endpoint: service.endpoint)
        } else if !manualHost.isEmpty, let port = NWEndpoint.Port(rawValue: Wire.port) {
            probe.start(endpoint: .hostPort(host: NWEndpoint.Host(manualHost), port: port))
        }
    }

    private func stopProbe() {
        probe.stop()
        probeStatus = nil
        probeConnected = false
    }

    // MARK: - 最近连接

    /// 读取最近连接过的电脑
    private func loadRecentReceivers() {
        guard let data = UserDefaults.standard.data(forKey: Self.recentReceiversKey),
              let list = try? JSONDecoder().decode([RecentReceiver].self, from: data) else {
            recentReceivers = []
            return
        }
        recentReceivers = list.sorted { $0.lastSeen > $1.lastSeen }
    }

    /// 记住一台电脑（最多保留 8 台）
    private func rememberReceiver(host: String, name: String) {
        var list = recentReceivers.filter { $0.host != host }
        list.insert(RecentReceiver(host: host, name: name, lastSeen: Date()), at: 0)
        let trimmed = Array(list.prefix(8))
        recentReceivers = trimmed
        if let data = try? JSONEncoder().encode(trimmed) {
            UserDefaults.standard.set(data, forKey: Self.recentReceiversKey)
        }
    }

    /// 点「最近连接」里的一台电脑
    func connect(toRecent receiver: RecentReceiver) {
        manualHost = receiver.host
        connect(toHost: receiver.host)
    }

    /// 调试用启动参数（仅供自动化测试，手动启动不生效）
    ///   -autoconnect <host>[:port]  启动后自动连接指定接收端
    ///   -focusaudio                 启动后把界面滚到「声音」卡片（方便截图）
    ///   -audiotest                  连上电脑后自动发一条声音控制指令（静音 + 音量 37%）
    ///   -automute                   启动后自动走一遍「开始投屏」的静音流程
    ///                               （App 在前台 + 同步压音量），用来验证系统音量是否真的变 0
    ///   -stopbroadcast              启动后自动点一次「停止投屏」（验证停止过程的界面反馈）
    private func applyDebugLaunchArguments() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-focusaudio") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.focusAudioCard = true
            }
        }
        if args.contains("-stopbroadcast") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                NSLog("[投屏] 调试：模拟点「停止投屏」")
                self.stopBroadcast()
            }
        }
        if args.contains("-automute") {
            // 复现「点开始投屏」那一刻：App 还活跃，同步把系统音量压到 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                NSLog("[投屏] 调试：模拟「开始投屏」，先设成 50%% 再同步静音")
                self.systemVolume.setVolume(0.5)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    self.mutePhoneForMirroring(immediately: true)
                }
            }
        }
        debugAudioTest = args.contains("-audiotest")
        guard let index = args.firstIndex(of: "-autoconnect"), index + 1 < args.count else { return }
        let target = String(args[index + 1])
        let parts = target.split(separator: ":")
        guard let first = parts.first, !first.isEmpty else { return }
        let host = String(first)
        let port = parts.count > 1 ? (UInt16(parts[1]) ?? Wire.port) : Wire.port
        // 画面由广播扩展独占上传，App 这边只有一条「只查状态」的探测连接，
        // 状态回报和声音控制指令都走它。
        manualHost = String(host)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host),
                                               port: NWEndpoint.Port(rawValue: port)!)
            // 只开探测连接（状态回报和指令都走这条）
            self.probe.start(endpoint: endpoint)
        }
    }

    deinit {
        discovery?.stop()
    }

    // MARK: - 界面文案

    /// 与电脑端的连接状态文案
    ///
    /// 画面由广播扩展独占上传，App 这边只有一条「只查状态」的探测连接，
    /// 所以这里显示的是这条连接的状态。
    var connectionStatusText: String {
        probeConnected ? "已连接" : "未连接"
    }

    /// 广播状态文案
    var broadcastStatusText: String {
        if broadcastStopping { return "正在停止" }
        return broadcastRunning ? "广播中" : "未开始"
    }

    /// 主按钮文案
    var actionTitle: String {
        if broadcastStopping { return "正在停止…" }
        return broadcastRunning ? "停止投屏" : "开始投屏"
    }

    /// 主按钮下方的说明
    var actionHint: String {
        if broadcastStopping {
            return "正在结束这次广播，请稍等。"
        }
        return broadcastRunning
            ? "点上面的「停止投屏」结束这次广播。"
            : "点击后在系统面板中选择「投屏广播」即可开始。"
    }

    /// 合并后的接收端列表：Bonjour 扫到的 + 最近连过的
    ///
    /// Bonjour 的服务名是「投屏-主机名」，最近连接的记录里存的是主机名 + IP，
    /// 同一台电脑原来会在列表里出现两次（一次在服务列表、一次在「最近连接」）。
    /// 现在合成一份：同一台电脑只出现一次，名字和 IP 一起显示。
    var receivers: [ReceiverEntry] {
        var entries: [ReceiverEntry] = []
        var merged = Set<String>()
        for service in services {
            let short = Self.shortHostName(service.name)
            let recent = recentReceivers.first { Self.sameHost($0.name, short) }
            if let recent { merged.insert(recent.host) }
            entries.append(ReceiverEntry(id: service.id,
                                         name: recent?.name ?? short,
                                         host: recent?.host,
                                         service: service,
                                         recent: recent))
        }
        // Bonjour 没扫到的那些（路由器开了 AP 隔离之类），还能从「最近连接」里连
        for recent in recentReceivers where !merged.contains(recent.host) {
            entries.append(ReceiverEntry(id: recent.host,
                                         name: recent.name,
                                         host: recent.host,
                                         service: nil,
                                         recent: recent))
        }
        return entries
    }

    /// 「投屏-appledemacbook-pro」→ 「appledemacbook-pro」
    static func shortHostName(_ serviceName: String) -> String {
        serviceName.hasPrefix("投屏-") ? String(serviceName.dropFirst(3)) : serviceName
    }

    /// 两个名字说的是同一台电脑吗
    static func sameHost(_ a: String, _ b: String) -> Bool {
        let norm: (String) -> String = { s in
            s.lowercased()
             .replacingOccurrences(of: ".local", with: "")
             .replacingOccurrences(of: "投屏-", with: "")
        }
        return norm(a) == norm(b)
    }

    /// 电脑端实际播放状态（和电脑端共享的同一个状态，电脑是权威）
    var computerStatusText: String {
        if !probeConnected {
            return "电脑：未连接"
        }
        let volume = String(format: "%.0f%%", computerVolume * 100)
        return computerMuted
            ? "电脑当前：已静音（音量 \(volume)）"
            : "电脑当前：正在播放（音量 \(volume)）"
    }

    /// 手机静音的实际状态（显示在「静音手机」开关名字后面）
    ///
    /// 只在手机**真的**静音时显示「手机已静音」，其它状态一律不显示。
    ///
    /// 以前这里还有「还没真的静音」「正在恢复音量…」两种提示，
    /// 它们跟着状态一变就闪（用户反馈：文案一闪一闪的，
    /// 反而看不清到底静音了没有），现在只留「手机已静音」这一种说法。
    var phoneMuteStatus: (text: String, icon: String, color: Color)? {
        phoneSystemMuted ? ("手机已静音", "speaker.slash.fill", Theme.accent) : nil
    }

    /// 投屏状态（就显示在广播图标旁边）
    ///
    /// 以前这里是两块：标题文字 + 一条单独的进度卡片，
    /// 同样的事说两遍。现在合成一块，图标右边两行字说完。
    var broadcastStatus: (title: String, detail: String) {
        if broadcastStopping {
            return (
                "正在结束这次广播",
                "已经通知电脑端去停广播扩展，等它退出…"
            )
        }
        if !broadcastRunning {
            return (
                "点击左侧图标开始投屏",
                "在系统面板里选择「投屏广播」；结束后在控制中心停止。"
            )
        }
        let ack = probeStatus
        if ack?.connected == true {
            if ack?.live == true {
                return (
                    "投屏进行中 · 画面已上传",
                    "\(ack?.device ?? "手机") 的画面已送到 \(ack?.ip ?? "电脑")"
                )
            }
            return (
                "投屏进行中 · 等待画面",
                "广播扩展已连上电脑，画面还没来（手机可能刚锁屏）"
            )
        }
        return (
            "投屏进行中 · 正在查找电脑",
            "已连上电脑，等待广播扩展接入…"
        )
    }

    // MARK: - 发现

    private func startDiscovery() {
        let discovery = ServiceDiscovery()
        self.discovery = discovery
        discovery.onChange = { [weak self] services in
            guard let self else { return }
            self.services = services
            // 广播进行中但探测连接还没连上时，一旦发现了接收端就立刻去探
            if self.broadcastRunning, !self.probeConnected {
                self.startProbe()
            }
        }
        discovery.start()
    }

    // MARK: - 连接

    /// 连接扫描到的接收端
    ///
    /// 画面由广播扩展独占上传，App 这边只需要一条「只查状态」的探测连接：
    /// 用来问电脑端「连上没有、画面新不新鲜」，以及收发声音控制的指令。
    func connect(to service: DiscoveredService) {
        probe.start(endpoint: service.endpoint)
        showNotice("已选择 \(service.name)。点「投屏」卡片里的广播图标开始投屏。", isError: false)
    }

    /// 连列表里的某台电脑
    ///
    /// 有 Bonjour 服务就用它（Mac 换 IP 也能连上），没有就用记住的 IP。
    func connect(to entry: ReceiverEntry) {
        if let service = entry.service {
            connect(to: service)
        } else if let recent = entry.recent {
            connect(toRecent: recent)
        }
    }

    /// 手动输入 IP 连接
    func connectManually() {
        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            showNotice("请输入电脑的 IP 地址，例如 192.168.1.5", isError: true)
            return
        }
        rememberReceiver(host: host, name: "电脑 \(host)")
        connect(toHost: host)
    }

    /// 连到某个明确的地址
    private func connect(toHost host: String) {
        guard !host.isEmpty else { return }
        guard let port = NWEndpoint.Port(rawValue: Wire.port) else { return }
        connect(to: .hostPort(host: NWEndpoint.Host(host), port: port), label: host)
    }

    private func connect(to endpoint: NWEndpoint, label: String) {
        probe.start(endpoint: endpoint)
        showNotice("正在连接 \(label)…", isError: false)
    }

    // MARK: - 采集与上传

    /// 刷新本机的屏幕录制可用性（模拟器等环境不支持）
    private func refreshRecorderAvailability() {
        recorderAvailable = RPScreenRecorder.shared().isAvailable
        NSLog("[投屏] 屏幕录制可用：\(recorderAvailable)")
    }

    /// 自检：确认广播扩展确实随 App 装进了手机
    ///
    /// 如果这里打印「内嵌插件目录不存在」，说明安装包里没有广播扩展，
    /// 系统选择器里自然不会出现「投屏广播」。
    private func logEmbeddedPlugins() {
        guard let plugInsURL = Bundle.main.builtInPlugInsURL else {
            NSLog("[投屏] 自检：内嵌插件目录不存在，广播扩展没有装进手机")
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: plugInsURL.path)) ?? []
        NSLog("[投屏] 自检：内嵌插件目录内容 = \(names)")
        for name in names where name.hasSuffix(".appex") {
            let url = plugInsURL.appendingPathComponent(name)
            guard let bundle = Bundle(url: url),
                  let ext = bundle.infoDictionary?["NSExtension"] as? [String: Any] else { continue }
            NSLog("[投屏] 自检：扩展 \(bundle.bundleIdentifier ?? name)，点标识 = \(ext["NSExtensionPointIdentifier"] ?? "?")，处理模式 = \(ext["RPBroadcastProcessMode"] ?? "?")")
        }
    }

    /// 主按钮动作
    func toggleMirror() {
        if broadcastRunning {
            stopBroadcast()
        } else {
            startBroadcast()
        }
    }

    /// 开始投屏：先静音手机，再拉起系统广播面板
    ///
    /// 静音必须**同步**做完，而且要赶在面板弹出**之前**：
    /// 面板一弹出来 App 就变成「非活跃」，`MPVolumeView` 里的音量滑块随之失效，
    /// 排队等下一个 runloop 再改就来不及了 —— 手机会照样响。
    func startBroadcast() {
        guard !broadcastRunning else { return }
        broadcastStopping = false
        stopFeedbackTimer?.invalidate()
        stopFeedbackTimer = nil
        // 先把状态通道连上：电脑端靠它告诉我们「广播到底开始没有」，
        // 这条连接断了，自动静音就会在 30 秒后被误判成「投屏没开始」而撤销。
        startProbe()
        mutePhoneForMirroring(immediately: true)
        pickerCoordinator.trigger()
    }

    /// 结束投屏
    ///
    /// 画面是广播扩展在上传，App 自己没有上传连接，也没法直接命令扩展停下来；
    /// 这里让电脑端转告：电脑收到后把 `stop` 发给广播扩展，
    /// 扩展会调用 `finishBroadcastWithError` 结束这次广播。
    ///
    /// 广播真正停下来要过一会儿（电脑转达 → 扩展退出 → 连接断开 → 电脑回报），
    /// 所以一按下去就先把界面切到「正在停止…」，
    /// 让用户立刻看到反馈，而不是对着一个没反应的按钮等。
    func stopBroadcast() {
        broadcastStopping = true
        var cmd = CmdPayload()
        cmd.action = "stopBroadcast"
        if probe.sendCommand(cmd) {
            showNotice("正在结束投屏…", isError: false)
        } else {
            // 探测连接断了（App 在后台待久了可能被系统掐掉）：等重连后补发
            pendingStopBroadcast = true
            showNotice("正在重新连接电脑，结束投屏的请求会自动补发。", isError: false)
        }
        // 手机该出声了
        restorePhoneAfterMirroring(reason: "用户点了停止投屏")
        // 兜底：过一会儿还没停下来，就告诉用户只能去控制中心停
        stopFeedbackTimer?.invalidate()
        stopFeedbackTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
            guard let self, self.broadcastStopping else { return }
            self.broadcastStopping = false
            self.showNotice("广播还没停下来，请到控制中心点一下「投屏广播」停止。", isError: true)
        }
    }

    // MARK: - 手机静音

    /// 投屏开始时自动把手机静音
    ///
    /// 「投屏开始时自动静音」这个策略开关打开时，开始投屏就把手机静音，
    /// 结束投屏再自动恢复。用户手动改过开关的话就不自动动了。
    ///
    /// `immediately` = true 表示**同步**把音量压下去。
    /// 必须在弹出系统广播面板**之前**做完：面板一弹出来 App 就变成「非活跃」，
    /// `MPVolumeView` 的音量滑块随之失效，这时候再改就改不动了
    /// （表现：开关显示已经打开，手机却照样响）。
    private func mutePhoneForMirroring(immediately: Bool = false) {
        guard autoMuteWhileMirroring else { return }
        phoneMutedByAuto = true
        setPhoneMuted(true, immediately: immediately, reason: "自动静音")
        muteTimer?.invalidate()
        // 用户要在系统面板里挑「投屏广播」，8 秒太短了——
        // 面板一关，App 就退到后台，手机也就没机会再落地静音了。
        // 给足时间：这段时间里广播真的开始了，定时器会被撤掉。
        muteTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard let self else { return }
            // 电脑端说广播在跑 → 说明早就开始了，别去动音量
            if self.macBroadcastRunning == true { return }
            // 广播还没真的开始 → 用户多半取消了，把音量还回去
            if !self.broadcastRunning {
                self.restorePhoneAfterMirroring(reason: "30 秒内没检测到广播开始")
                self.showNotice("投屏没有开始，手机音量已恢复。", isError: false)
            }
        }
    }

    /// 结束投屏时恢复手机音量（只恢复「自动静音」那一次）
    private func restorePhoneAfterMirroring(reason: String = "") {
        guard phoneMutedByAuto else { return }
        phoneMutedByAuto = false
        NSLog("[投屏] 恢复手机音量（%@）", reason)
        setPhoneMuted(false, reason: "自动恢复")
    }

    /// 确认广播真的停了，才把界面切回「开始投屏」
    ///
    /// 电脑端说「广播停了」，依据是**上传连接断开了**；
    /// 但系统自己的广播收尾（状态栏的录制标记、控制中心里的条目）
    /// 往往还要再过一会儿才消失。
    ///
    /// 用户主动点了「停止投屏」时（`waitForCapture` = true），
    /// 这里再确认一次：本机是不是还在被采集，还在采集就继续等（最多 5 秒）——
    /// 否则用户会看到「手机明明还在投、按钮却已经变回开始投屏」的错位状态。
    ///
    /// 广播是用户自己在控制中心停掉的时候不用等：
    /// 那种情况上传连接早就断了，广播确实已经结束。
    private func confirmBroadcastStopped(waitForCapture: Bool = true, after attempt: Int = 0) {
        if waitForCapture, SceneCaptureObserver.isScreenCaptured, attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.confirmBroadcastStopped(waitForCapture: true, after: attempt + 1)
            }
            return
        }
        NSLog("[投屏] 广播已确认停止")
        broadcastRunning = false
        broadcastStopping = false
        stopFeedbackTimer?.invalidate()
        stopFeedbackTimer = nil
        restorePhoneAfterMirroring(reason: "确认广播已结束")
    }

    /// 采纳电脑端说的「广播有没有在跑」
    ///
    /// App 自己只能看到「本机屏幕是不是被采集」：
    /// 广播一开始，App 就退到后台，这个判断随即失灵，
    /// 于是「30 秒还没开始就恢复音量」的定时器会把刚压下去的静音又放出来，
    /// 静音开关于是自己跳来跳去。
    ///
    /// 电脑端能看到广播扩展的连接，它说了算。
    private func adoptBroadcastState(_ running: Bool) {
        let wasRunning = broadcastRunning
        if running {
            if !broadcastRunning { broadcastRunning = true }
            everSawBroadcast = true
            // 电脑端说广播还在跑 → 说明停止指令还没生效（扩展要退出一会儿），
            // 这时候**不能**把「正在停止」清掉：按钮要等广播真的停了才变回去。
            // 万一真停不掉，10 秒后的兜底提示会收尾。
            // 广播确实在跑，不用再等「30 秒还没开始就恢复音量」
            if muteTimer != nil {
                muteTimer?.invalidate()
                muteTimer = nil
            }
        } else if broadcastStopping {
            // 电脑端说广播没了 → 但还要确认系统那边也真的收尾了，才切回「开始投屏」
            confirmBroadcastStopped(waitForCapture: true)
        } else if wasRunning, macBroadcastRunning == true {
            // 广播是用户自己在控制中心停掉的 → 确实已经结束，不用再等
            confirmBroadcastStopped(waitForCapture: false)
        }
        macBroadcastRunning = running
    }

    /// 改手机的静音状态（会落到系统音量上，并同步给电脑端）
    ///
    /// `reason` 只用来排查：记一笔「这次的静音意图是被谁改的」，
    /// 电脑端的日志里能直接看出来开关是自己跳的、还是电脑端指令、
    /// 还是投屏时自动静音导致的。
    private func setPhoneMuted(_ muted: Bool, immediately: Bool = false, reason: String) {
        guard muted != phoneMuted else {
            // 状态没变，但音量可能还没落地（后台 → 前台），照样再试一次
            applyPhoneMuteToSystem(immediately: immediately)
            notifyPhoneMuted()
            return
        }
        phoneMuted = muted
        recordIntentChange(reason, newState: muted)
        applyPhoneMuteToSystem(immediately: immediately)
        notifyPhoneMuted()
    }

    /// 用户在界面上点了「静音手机」
    ///
    /// 这是手动操作：即便之前是「投屏开始时自动静音」造成的，
    /// 手动改过之后就不再自动恢复了。
    func setPhoneMuteRequested(_ muted: Bool) {
        phoneMutedByAuto = false
        // 用户正在 App 界面里操作，App 一定是「活跃」的，同步改立刻见效
        setPhoneMuted(muted, immediately: true, reason: "用户开关")
    }

    /// App 回到前台时调用
    ///
    /// 后台期间 MPVolumeView 改不动音量，所以静音只能等回到前台才落地。
    func handleAppForeground() {
        // 广播扩展在后台跑着，我们看不到它的状态，用系统的采集状态判断一下
        let capturing = SceneCaptureObserver.isScreenCaptured
        if capturing {
            broadcastRunning = true
            everSawBroadcast = true
        }
        // 后台期间定下的静音状态，现在才有机会落到系统音量上
        refreshActualMuteState()
        if phoneMuted != phoneSystemMuted {
            // 刚回到前台，App 一定是「活跃」的，直接同步改
            applyPhoneMuteToSystem(immediately: true)
            notifyPhoneMuted()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard self.phoneMuted == self.phoneSystemMuted else { return }
                self.showNotice(
                    self.phoneMuted ? "已按电脑端的要求静音手机。" : "已按电脑端的要求恢复手机音量。",
                    isError: false
                )
            }
        }
        // 广播可能刚结束，但 `UIScreen.isCaptured` 是启发式的：
        // 系统面板一关、扩展还没接管的那一瞬间，它也会返回 false。
        // 这时贸然恢复音量，手机会突然又响起来
        // （用户看到的「静音开关是开的，手机却还是有声音」）。
        // 所以要确认广播真的结束了才恢复。
        scheduleRestoreIfBroadcastReallyEnded()
    }

    /// 确认广播真的结束了，才把手机音量还回去
    ///
    /// 只在「确实见过广播在跑」的前提下才恢复：
    /// App 刚启动、或者系统面板刚关掉的那一瞬间，
    /// `UIScreen.isCaptured` 都可能返回 false，
    /// 那时候恢复音量会让刚压下去的静音白做一遍。
    private func scheduleRestoreIfBroadcastReallyEnded() {
        muteRestoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.everSawBroadcast else { return }
            // 电脑端说广播还在跑 → 千万别恢复音量
            if self.macBroadcastRunning == true { return }
            guard !SceneCaptureObserver.isScreenCaptured else { return }
            self.restorePhoneAfterMirroring(reason: "确认广播已结束")
        }
        muteRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // MARK: - 电脑端下发的指令

    private func apply(_ cmd: CmdPayload) {
        switch cmd.action {
        case "setPhoneMuted":
            // 电脑端要控制手机自己出不出声
            if let muted = cmd.muted { adoptPhoneMute(muted) }
        case "computerAudioState":
            // 电脑端回报自己的播放状态
            adoptComputerState(muted: cmd.muted, volume: cmd.volume)
        default:
            break
        }
    }

    /// 执行「静音手机」
    ///
    /// MPVolumeView 在 App 退到后台后就不再响应系统音量，
    /// 所以后台收到指令先记下来，等回到前台再执行。
    ///
    /// 这里是手机端的权威实现：状态先记下，音量能不能改是另一回事，
    /// 改不动就等回到前台。
    private func adoptPhoneMute(_ muted: Bool) {
        // 电脑端刚发过来的请求：可能已经过期（比如用户又切了一次），要认最新的
        if muted != phoneMuted {
            phoneMuted = muted
            phoneMutedByAuto = false
            recordIntentChange("电脑指令", newState: muted)
        }
        applyPhoneMuteToSystem()
        notifyPhoneMuted()
    }

    /// 刷新「系统是不是真的静音了」
    ///
    /// 只看系统实际输出音量：静音按钮打开了但音量没压下去，
    /// 界面要显示「还没真的静音」，不能显示「已静音」。
    private func refreshActualMuteState() {
        let muted = systemVolume.currentVolume <= 0.001
        if phoneSystemMuted != muted {
            phoneSystemMuted = muted
        }
    }

    /// 把共享的静音状态落到手机的系统音量上
    ///
    /// 以前这里有个「App 在后台就不动」的判断，结果投屏时 App 一直在后台，
    /// 「静音手机」从头到尾没真正生效过（手机上照样响）。
    ///
    /// 现在前后台都照样试：投屏时 App 虽然在后台，但它还有探测连接和定时器，
    /// 并没有被系统挂起，MPVolumeView 这时通常仍然能改系统音量。
    /// 万一真改不动（被挂起、或滑块还没准备好），下一轮探测会再试一次。
    ///
    /// `immediately` = true 表示同步改完（见 `SystemVolumeController.mute`）。
    private func applyPhoneMuteToSystem(immediately: Bool = false) {
        isApplyingVolume = true
        if phoneMuted {
            systemVolume.mute(immediately: immediately)
        } else {
            systemVolume.unmute(immediately: immediately)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.isApplyingVolume = false
            // 改完再核一次：到底有没有真的变成静音
            self.refreshActualMuteState()
        }
    }

    /// 系统音量真的变了（我们自己改的，或者用户按了音量键）
    private func handleSystemVolumeChanged(_ value: Float) {
        // 重入保护：处理过程中读音量可能会又触发一条通知
        if isHandlingVolumeEvent {
            phoneSystemMuted = value <= 0.001
            return
        }
        isHandlingVolumeEvent = true
        defer { isHandlingVolumeEvent = false }

        // 系统通知的音量**有可能是旧值**：我们自己刚改完，系统那边还没生效，
        // 这时再来一条带着旧值的通知，就会把「静音意图」带偏
        //（表现：静音开关自己跳来跳去，状态文字在「手机已静音 / 正在恢复音量…」之间闪）。
        // 所以只认和当前真实音量对得上的那个值，对不上就当这条通知过期了。
        let current = systemVolume.currentVolume
        guard abs(value - current) < 0.02 else {
            // 过期通知：只更新「实际状态」，绝不碰「静音意图」
            phoneSystemMuted = current <= 0.001
            lastVolumeEvent = String(format: "过期音量事件%.2f(当前%.2f)", value, current)
            return
        }

        let muted = value <= 0.001
        let changed = phoneSystemMuted != muted
        phoneSystemMuted = muted
        // 我们自己造成的音量变化：只更新「实际状态」，不碰「静音意图」。
        // 否则用户明明把开关关了，界面又被弹回「开」（用户看到的「开关失效」）。
        let ownChange = isApplyingVolume || systemVolume.isOwnChange(value)
        lastVolumeEvent = String(format: "音量事件%.2f(自己=%@) 前意图=%@",
                                  value,
                                  ownChange ? "是" : "否",
                                  phoneMuted ? "静音" : "响铃")
        if !ownChange, phoneMuted != muted {
            // 用户自己在手机上动了音量 → 共享状态跟着变，并告诉电脑端
            phoneMutedByAuto = false
            phoneMuted = muted
            // 他自己调过的音量要记住：以后「恢复音量」按这个值来
            if !muted { systemVolume.rememberUserVolume(value) }
            recordIntentChange("音量事件", newState: muted)
            notifyPhoneMuted()
        } else if changed {
            // 状态没变但实际生效情况变了（比如刚才的静音真的生效了），也要报一声
            notifyPhoneMuted()
        }
    }

    /// 记一笔「静音意图是被什么改掉的」（排查开关自己跳用）
    ///
    /// 电脑端的日志里能直接看到这些原因，
    /// 不用再靠猜「到底是用户点的、电脑端下的、还是自动静音」。
    private func recordIntentChange(_ reason: String, newState: Bool) {
        let text = "\(reason)→\(newState ? "静音" : "响铃")"
        intentChanges.append(text)
        if intentChanges.count > 4 { intentChanges.removeFirst() }
        NSLog("[投屏] 静音意图：%@", text)
    }

    /// 排查用的状态快照（手机 → 电脑）
    ///
    /// 包含「我们打算静音吗」这个意图，
    /// 真机在后台时到底是意图变了还是实际没落地，看这一行就分得清。
    private var diagnosticsText: String {
        let changes = intentChanges.isEmpty ? "无" : intentChanges.joined(separator: " / ")
        return "\(systemVolume.diagnostics) · 意图\(phoneMuted ? "静音" : "响铃") · \(lastVolumeEvent) · 变更\(changes)"
    }

    /// 把手机的静音状态告诉电脑端
    ///
    /// 连「实际生效了没有」一起报过去，电脑端才能如实显示。
    /// 再附上一份状态快照，真机在后台时卡在哪一步，电脑端的日志里能直接看到。
    private func notifyPhoneMuted() {
        var cmd = CmdPayload()
        cmd.action = "phoneMutedState"
        cmd.muted = phoneMuted
        cmd.actualMuted = systemVolume.currentVolume <= 0.001
        cmd.diagnostics = diagnosticsText
        probe.sendCommand(cmd)
    }

    /// 采纳电脑端回报的播放状态
    ///
    /// 电脑是权威，但它回报的可能是在我们发指令之前生成的旧值，
    /// 这类要丢掉，否则刚拖完的滑杆会被弹回去。
    private func adoptComputerState(muted: Bool?, volume: Double?) {
        let recent = Date().timeIntervalSince(lastComputerCommandAt) < 0.6
        isSyncingComputerState = true
        defer { isSyncingComputerState = false }

        if let muted {
            // 和我们刚发的一致 → 是确认；很久没发过了 → 是电脑那边自己改的
            if muted == lastSentComputerMuted || !recent {
                computerMuted = muted
            }
        }
        if let volume {
            if abs(volume - (lastSentComputerVolume ?? -1)) < 0.0001 || !recent {
                computerVolume = max(0, min(1, volume))
            }
        }
    }

    // MARK: - 控制电脑的声音

    /// 往电脑端发声音控制指令
    ///
    /// 走探测连接：画面由广播扩展独占上传，App 这边只有这一条连接。
    private func sendComputerAudio(muted: Bool?, volume: Double?) {
        var cmd = CmdPayload()
        cmd.action = "setComputerAudio"
        cmd.muted = muted
        cmd.volume = volume

        guard probe.sendCommand(cmd) else { return }
        if let muted { lastSentComputerMuted = muted }
        if let volume { lastSentComputerVolume = volume }
        lastComputerCommandAt = Date()
    }

    /// 拖动「电脑音量」滑杆时合并发送：松手前 0.08 秒内只发最后一次
    private func scheduleComputerVolumeSend() {
        volumeSendTimer?.invalidate()
        volumeSendTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.sendComputerAudio(muted: nil, volume: self.computerVolume)
        }
    }

    /// 调试用：自动给电脑发一条声音控制指令
    private func runAudioCommandTest() {
        NSLog("[投屏] 调试：向电脑下发声音指令（静音，音量 37%%）")
        sendComputerAudio(muted: true, volume: 0.37)
        computerMuted = true
        computerVolume = 0.37
    }

    // MARK: - 广播状态

    /// 场景采集状态变化（由 `SceneCaptureObserver` 回调）
    func setSceneCaptured(_ captured: Bool) {
        // 电脑端说广播还在跑的时候，别被本机这个启发式判断带偏
        if !captured, macBroadcastRunning == true { return }
        // 正在停止：别因为本机先看到「没在采集」就急着把按钮切回「开始投屏」，
        // 等「真的停了」的确认走完（见 confirmBroadcastStopped）
        if !captured, broadcastStopping { return }
        guard broadcastRunning != captured else { return }
        broadcastRunning = captured
        showNotice(captured ? "投屏已开始。" : "投屏已结束。", isError: false)
        if captured {
            // 广播真的开始了，把刚才那个「没开始就恢复音量」的定时器撤掉
            muteTimer?.invalidate()
            muteTimer = nil
            everSawBroadcast = true
            startProbe()
        } else {
            // 注意：这里**不要**关掉探测连接。
            // 它是「问电脑广播到底跑没跑」的唯一通道，也是发「结束投屏」的通道，
            // 靠本机这个启发式判断去关它，一误判就两头都断了。
            // 广播结束，手机该出声了
            // （同样要确认一下，别把「面板刚关」当成广播结束）
            scheduleRestoreIfBroadcastReallyEnded()
        }
    }

    // MARK: - 扫码唤起

    /// 处理 `screenmirror://<host>:<port>` 链接
    func handle(url: URL) {
        guard let target = MirrorURL.parse(url) else {
            showNotice("无法识别的链接：\(url.absoluteString)", isError: true)
            return
        }
        manualHost = target.host

        showNotice(
            "已连接 \(target.host):\(target.port)，请点下方按钮开始系统广播。",
            isError: false
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            // 同样要在弹出广播面板之前同步把手机静音
            self?.mutePhoneForMirroring(immediately: true)
            self?.pickerCoordinator.trigger()
        }
    }

    // MARK: - 工具

    private func showNotice(_ text: String, isError: Bool) {
        notice = Notice(text: text, isError: isError)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

// MARK: - 最近连接

/// 最近连接过的一台电脑
struct RecentReceiver: Identifiable, Codable, Equatable {
    var id: String { host }
    /// 电脑的局域网地址
    var host: String
    /// 显示用名字
    var name: String
    /// 最后一次见到它的时间
    var lastSeen: Date
}

/// 接收端列表里的一项（一台电脑）
///
/// Bonjour 扫到的服务（只有名字）和最近连过的记录（名字 + IP）
/// 说的是同一台电脑时合成一条，避免同一台机器在列表里出现两次。
struct ReceiverEntry: Identifiable {
    var id: String
    /// 显示名（主机名）
    var name: String
    /// 局域网地址（知道的话）
    var host: String?
    /// Bonjour 服务（有它就优先用它连接，Mac 换 IP 也能连上）
    var service: DiscoveredService?
    /// 最近连过的记录
    var recent: RecentReceiver?
}

// MARK: - 唤起链接解析

/// 解析唤起链接 `screenmirror://<host>:<port>`
///
/// 兼容两种写法：
/// - `screenmirror://192.168.1.5:8790`（端口写在 host 段）
/// - `screenmirror://192.168.1.5/8790`（端口写在路径段）
enum MirrorURL {
    struct Target: Equatable {
        let host: String
        let port: UInt16
    }

    static func parse(_ url: URL) -> Target? {
        parse(url.absoluteString)
    }

    static func parse(_ raw: String) -> Target? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // 去掉 scheme
        if let range = text.range(of: "://") {
            let scheme = text[..<range.lowerBound]
            guard scheme.lowercased() == "screenmirror" else { return nil }
            text = String(text[range.upperBound...])
        } else if text.lowercased().hasPrefix("screenmirror:") {
            text = String(text.dropFirst("screenmirror:".count))
        }

        // 去掉查询串与片段
        if let index = text.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            text = String(text[..<index])
        }
        while text.hasSuffix("/") {
            text.removeLast()
        }
        guard !text.isEmpty else { return nil }

        var hostPart = text
        var portPart: String?

        // 路径写法：host/port
        if let slash = text.firstIndex(of: "/") {
            hostPart = String(text[..<slash])
            portPart = text[text.index(after: slash)...].split(separator: "/").first.map(String.init)
        }

        // IPv6 写法：[::1]:8790
        if hostPart.hasPrefix("[") {
            guard let close = hostPart.firstIndex(of: "]") else { return nil }
            let inner = String(hostPart[hostPart.index(after: hostPart.startIndex)..<close])
            let tail = String(hostPart[hostPart.index(after: close)...])
            if tail.hasPrefix(":") {
                portPart = String(tail.dropFirst())
            }
            return Target(host: inner, port: portPart.flatMap { UInt16($0) } ?? Wire.port)
        }

        // 主机写法：host:port
        if let colon = hostPart.lastIndex(of: ":") {
            let tail = String(hostPart[hostPart.index(after: colon)...])
            if let value = UInt16(tail) {
                portPart = String(value)
                hostPart = String(hostPart[..<colon])
            }
        }

        hostPart = hostPart.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !hostPart.isEmpty, !hostPart.contains(where: { $0.isWhitespace }) else { return nil }
        return Target(host: hostPart, port: portPart.flatMap { UInt16($0) } ?? Wire.port)
    }
}

// MARK: - 局域网发现

/// 局域网里发现的一台 Mac 接收端
struct DiscoveredService: Identifiable {
    /// 唯一标识（服务名 + 域名）
    let id: String
    /// 服务名，形如「投屏-XXX」
    let name: String
    let type: String
    let domain: String
    let interface: NWInterface?

    /// Bonjour 服务端点，交给系统解析后即可连接
    var endpoint: NWEndpoint {
        .service(name: name, type: type, domain: domain, interface: interface)
    }
}

/// Bonjour 扫描器：找出局域网里广播 `_mirrorscreen._tcp` 的接收端
final class ServiceDiscovery {
    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "com.screenmirroring.discovery")

    /// 扫描结果（主线程回调）
    var onChange: (([DiscoveredService]) -> Void)?

    init() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        self.browser = NWBrowser(for: .bonjour(type: Wire.bonjourType, domain: nil), using: params)
    }

    func start() {
        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                NSLog("[投屏] 扫描失败：\(error.localizedDescription)")
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let services: [DiscoveredService] = results.compactMap { result in
                // Bonjour 浏览到的结果，端点里带着服务名/类型/域名
                guard case let .service(name, type, domain, interface) = result.endpoint else { return nil }
                return DiscoveredService(
                    id: "\(name)@\(domain)",
                    name: name,
                    type: type,
                    domain: domain,
                    interface: interface
                )
            }
            DispatchQueue.main.async {
                self.onChange?(services)
            }
            if !services.isEmpty {
                NSLog("[投屏] 扫描到接收端：\(services.map(\.name).joined(separator: "、"))")
            }
        }
        browser.start(queue: queue)
    }

    func stop() {
        browser.cancel()
    }
}

// MARK: - 系统广播选择器

/// 广播扩展的 Bundle ID
enum BroadcastExtension {
    static let bundleID = "com.screenmirroring.phone.broadcast"
}

/// 广播选择器的协调器
///
/// `RPSystemBroadcastPickerView` 只公开了 `preferredExtension` / `showsMicrophoneButton`，
/// 没有公开「弹出选择面板」的接口，这里通过触发它内部的按钮来拉起系统面板。
final class BroadcastPickerCoordinator: NSObject {
    /// 当前挂载在界面上的系统选择器
    weak var picker: RPSystemBroadcastPickerView?

    /// 拉起失败时的回调（提示用户直接点击界面上的广播图标）
    var onTriggerFailed: (() -> Void)?

    /// 触发系统广播选择面板
    /// - Returns: 是否成功触发
    @discardableResult
    func trigger() -> Bool {
        guard let picker else { return false }
        return triggerPicker(picker)
    }

    /// 拉起系统面板
    ///
    /// `RPSystemBroadcastPickerView` 的内部结构不是公开 API：
    /// 有的系统版本里它自身就是 `UIControl`，有的版本里真正的按钮是它的子视图。
    /// 两种情况都试一遍，保证「开始投屏」按钮一定能拉起系统选择面板。
    private func triggerPicker(_ picker: RPSystemBroadcastPickerView) -> Bool {
        if let button = firstButton(in: picker) {
            NSLog("[投屏] 系统选择器：命中内部按钮 \(type(of: button))")
            button.sendActions(for: .touchUpInside)
            return true
        }
        if let control = firstControl(in: picker) {
            NSLog("[投屏] 系统选择器：命中内部控件 \(type(of: control))")
            control.sendActions(for: .touchUpInside)
            return true
        }
        NSLog("[投屏] 系统选择器：没有找到可触发的控件")
        return false
    }

    /// 深度优先找第一个真正的按钮
    private func firstButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton { return button }
            if let found = firstButton(in: subview) { return found }
        }
        return nil
    }

    /// 深度优先找第一个可触发的控件
    private func firstControl(in view: UIView) -> UIControl? {
        for subview in view.subviews {
            if let control = subview as? UIControl { return control }
            if let found = firstControl(in: subview) { return found }
        }
        return nil
    }
}

/// 把系统广播选择器包进 SwiftUI
struct BroadcastPickerView: UIViewControllerRepresentable {
    let preferredExtension: String
    let coordinator: BroadcastPickerCoordinator

    func makeCoordinator() -> BroadcastPickerCoordinator {
        coordinator
    }

    func makeUIViewController(context: Context) -> BroadcastPickerHostController {
        let controller = BroadcastPickerHostController()
        controller.preferredExtension = preferredExtension
        controller.coordinator = coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: BroadcastPickerHostController, context: Context) {
        uiViewController.preferredExtension = preferredExtension
    }
}

/// 承载 `RPSystemBroadcastPickerView` 的容器控制器
final class BroadcastPickerHostController: UIViewController {
    private let picker = RPSystemBroadcastPickerView(frame: .zero)

    /// 与 SwiftUI 侧共享的协调器
    weak var coordinator: BroadcastPickerCoordinator?

    var preferredExtension: String = BroadcastExtension.bundleID {
        didSet { picker.preferredExtension = preferredExtension }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        picker.backgroundColor = .clear
        // 只保留广播图标，避免误触发麦克风按钮
        picker.showsMicrophoneButton = false
        picker.preferredExtension = preferredExtension
        picker.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(picker)
        NSLayoutConstraint.activate([
            picker.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            picker.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            picker.widthAnchor.constraint(equalToConstant: 64),
            picker.heightAnchor.constraint(equalToConstant: 64)
        ])
        coordinator?.picker = picker
    }
}

// MARK: - 场景采集状态

/// 观察系统「场景正在被采集」的状态，用来判断系统广播是否在进行
///
/// iOS 18 起没有公开 `RPSystemBroadcastPickerView` 的 delegate，
/// 因此只能用 `UISceneCaptureState` 做启发式判断：屏幕被系统采集时通常意味着广播正在进行。
struct SceneCaptureObserver: UIViewControllerRepresentable {
    let onChange: (Bool) -> Void

    /// 当前屏幕是否正在被采集
    ///
    /// App 回到前台时用它判断广播是不是还在进行
    /// （后台的定时器会被挂起，回前台后状态可能已经过期了）。
    static var isScreenCaptured: Bool {
        UIScreen.main.isCaptured
    }

    func makeUIViewController(context: Context) -> SceneCaptureController {
        let controller = SceneCaptureController()
        controller.onChange = onChange
        return controller
    }

    func updateUIViewController(_ controller: SceneCaptureController, context: Context) {
        controller.onChange = onChange
    }
}

/// 承载场景采集状态的控制器
final class SceneCaptureController: UIViewController {
    var onChange: ((Bool) -> Void)?

    private var timer: Timer?
    private var lastValue = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.report()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        report()
    }

    deinit {
        timer?.invalidate()
    }

    private func report() {
        let captured: Bool
        if #available(iOS 17.0, *) {
            captured = traitCollection.sceneCaptureState == .active
        } else {
            captured = UIScreen.main.isCaptured
        }
        guard captured != lastValue else { return }
        lastValue = captured
        onChange?(captured)
    }
}

// MARK: - 界面

/// 深色主题配色
enum Theme {
    static let background = Color(red: 0.06, green: 0.07, blue: 0.09)
    static let card = Color(red: 0.13, green: 0.14, blue: 0.17)
    static let accent = Color(red: 0.24, green: 0.78, blue: 0.56)
    static let warn = Color(red: 0.98, green: 0.70, blue: 0.28)
    static let danger = Color(red: 0.95, green: 0.40, blue: 0.42)
}

// MARK: - 系统开关

/// 系统的开关控件（`UISwitch`）
///
/// **不用 SwiftUI 的 `Toggle`**，这是个踩过的坑：
/// `Toggle` 内部自己存着一份开关状态，一旦模型的状态被**外部**改过
/// （电脑端下发指令、投屏时自动静音、系统音量事件），
/// 它就会把**旧值**写回绑定 → 模型跟着被改回去 → 开关自己来回跳
/// （用户反馈「静音手机开关自己跳」，连带着旁边的文案一闪一闪）。
///
/// `UISwitch` 只在用户真的拨动它时才发 `valueChanged`，
/// 程序改 `isOn` 不会触发回调，
/// 所以「模型 → 界面」这一路是单向的，根本不存在写回来这回事。
///
/// - Parameters:
///   - isOn: 当前显示的状态（由外部给，比如 `model.phoneMuted`）
///   - onChange: 用户拨动时回调（只有用户操作才会调）
struct SystemSwitch: UIViewRepresentable {
    var isOn: Bool
    var onChange: (Bool) -> Void

    func makeUIView(context: Context) -> UISwitch {
        let view = UISwitch()
        view.onTintColor = UIColor(Theme.accent)
        view.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged), for: .valueChanged)
        return view
    }

    func updateUIView(_ uiView: UISwitch, context: Context) {
        // 协调器要拿到最新的回调（SwiftUI 每次重建都会给新的闭包）
        context.coordinator.parent = self
        // 只有真的不一样才写：程序写 `isOn` 不会触发 `valueChanged`
        if uiView.isOn != isOn { uiView.isOn = isOn }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject {
        var parent: SystemSwitch

        init(_ parent: SystemSwitch) { self.parent = parent }

        @objc func valueChanged(_ sender: UISwitch) {
            parent.onChange(sender.isOn)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 14) {
                    header
                    noticeArea
                    broadcastCard
                    connectionCard
                    actionArea
                    statsCard
                    audioCard
                        .id("audio-card")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .onChange(of: model.focusAudioCard) { on in
                if on { proxy.scrollTo("audio-card", anchor: .top) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background.ignoresSafeArea())
        .background(
            // 观察系统是否正在采集屏幕，用来判断广播是否在进行
            SceneCaptureObserver { captured in
                model.setSceneCaptured(captured)
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
        )
        .background(
            // 系统音量视图：只用来在投屏时把手机静音，界面上看不到它
            SystemVolumeView(controller: model.systemVolume)
                .frame(width: 44, height: 44)
                .opacity(0.01)
                .allowsHitTesting(false)
        )
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("投屏")
                    .font(.system(size: 30, weight: .bold))
                Spacer()
                StatusBadge(connected: model.probeConnected)
            }
            Text("把这台 iPhone 的屏幕实时投到 Mac 上")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var noticeArea: some View {
        if let notice = model.notice {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(notice.isError ? Theme.danger : Theme.accent)
                Text(notice.text)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    model.notice = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (notice.isError ? Theme.danger : Theme.accent).opacity(0.12),
                in: RoundedRectangle(cornerRadius: 12)
            )
        }
    }

    // MARK: - 投屏

    private var broadcastCard: some View {
        Card(title: "投屏", icon: "rectangle.on.rectangle") {
            Text("画面由系统广播扩展采集并上传，切到别的 App 也不会断。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 14) {
                // `RPSystemBroadcastPickerView` 自带的广播图标在 iOS 上不渲染（只剩一块空白），
                // 所以这里叠一个自己的图标；系统选择器仍然在下面，程序化拉起面板靠它。
                ZStack {
                    BroadcastPickerView(
                        preferredExtension: BroadcastExtension.bundleID,
                        coordinator: model.pickerCoordinator
                    )
                    .frame(width: 64, height: 64)

                    ZStack {
                        RoundedRectangle(cornerRadius: 16)
                            .fill(Theme.accent.opacity(0.15))
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .frame(width: 52, height: 52)
                    .contentShape(RoundedRectangle(cornerRadius: 16))
                    // 和「开始投屏」按钮走同一条路：先静音手机，再拉起系统面板
                    .onTapGesture { model.startBroadcast() }
                    // 程序化拉起失败时把点击让给下面的系统选择器
                    .allowsHitTesting(!model.pickerFallbackMode)
                }
                .frame(width: 64, height: 64)

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.broadcastStatus.title)
                        .font(.system(size: 14, weight: .medium))
                    Text(model.broadcastStatus.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 主操作

    private var actionArea: some View {
        VStack(spacing: 8) {
            Button {
                model.toggleMirror()
            } label: {
                Text(model.actionTitle)
                    .font(.system(size: 20, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 60)
            }
            .buttonStyle(.plain)
            .background(actionColor, in: RoundedRectangle(cornerRadius: 18))
            .foregroundStyle(.white)
            // 正在停止的时候不让再点，免得连点一堆请求
            .disabled(model.broadcastStopping)
            .opacity(model.broadcastStopping ? 0.7 : 1)

            Text(model.actionHint)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionColor: Color {
        if model.broadcastStopping { return Color.gray.opacity(0.45) }
        return model.broadcastRunning ? Theme.warn : Theme.accent
    }

    // MARK: - 接收端

    private var connectionCard: some View {
        Card(title: "接收端", icon: "desktopcomputer") {
            HStack {
                Text("连接状态")
                    .font(.system(size: 14))
                Spacer()
                Text(model.connectionStatusText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(connectionColor)
            }

            // 一份列表：Bonjour 扫到的 + 最近连过的（同一台电脑只出现一次）
            if model.receivers.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在扫描局域网里的接收端…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(model.receivers) { entry in
                        Button {
                            model.connect(to: entry)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: entry.service != nil
                                      ? "desktopcomputer"
                                      : "clock.arrow.circlepath")
                                    .foregroundStyle(Theme.accent)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.name)
                                        .font(.system(size: 15))
                                        .foregroundStyle(.primary)
                                    if let host = entry.host {
                                        Text(host)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider().overlay(Color.white.opacity(0.08))

            VStack(alignment: .leading, spacing: 6) {
                Text("手动连接")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    TextField("电脑 IP，例如 192.168.1.5", text: $model.manualHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    Button("连接") {
                        model.connectManually()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                }
            }
        }
    }

    private var connectionColor: Color {
        model.probeConnected ? Theme.accent : .secondary
    }

    // MARK: - 状态

    private var statsCard: some View {
        Card(title: "投屏状态", icon: "waveform.path.ecg") {
            InfoRow(title: "广播状态", value: model.broadcastStatusText)
            InfoRow(
                title: "屏幕录制",
                value: model.recorderAvailable ? "可用" : "当前设备不支持",
                valueColor: model.recorderAvailable ? Theme.accent : Theme.danger
            )
            InfoRow(title: "电脑连接", value: model.connectionStatusText)
            InfoRow(title: "网络延迟", value: model.latencyMs > 0 ? "\(Int(model.latencyMs.rounded())) ms" : "—")
        }
    }

    // MARK: - 声音

    /// 声音：手机与电脑两边的开关都在这里
    private var audioCard: some View {
        Card(title: "声音", icon: "speaker.wave.2.fill") {
            // MARK: 手机这边
            sectionLabel("手机", icon: "iphone")
            // 「静音手机」这一行：实际状态就跟在开关名字后面，
            // 不用再单独占一行（那样要上下扫一眼才知道开关到底生效没）
            HStack(spacing: 8) {
                Text("静音手机")
                    .font(.system(size: 14))

                if let status = model.phoneMuteStatus {
                    Label(status.text, systemImage: status.icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(status.color)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                SystemSwitch(isOn: model.phoneMuted) { newValue in
                    model.setPhoneMuteRequested(newValue)
                }
            }

            HStack(spacing: 8) {
                Text("投屏开始时自动静音")
                    .font(.system(size: 14))
                Spacer(minLength: 0)
                SystemSwitch(isOn: model.autoMuteWhileMirroring) { newValue in
                    model.autoMuteWhileMirroring = newValue
                }
            }

            Text("「静音手机」和电脑端的同名开关是同一个状态，哪边点都行。打开后会把手机的系统音量压到 0，声音改由电脑播放。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("「投屏开始时自动静音」只在点「开始投屏」时自动静音一次，结束投屏会自动恢复；手动改过上面的开关就不动了。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(Color.white.opacity(0.10))

            // MARK: 电脑这边
            sectionLabel("电脑", icon: "desktopcomputer")
            // 和电脑端的同名开关用同一个说法、同一极性：
            // 打开 = 电脑在放手机传来的声音，关闭 = 电脑别出声
            HStack(spacing: 8) {
                Text("播放手机传来的声音")
                    .font(.system(size: 14))
                Spacer(minLength: 0)
                SystemSwitch(isOn: !model.computerMuted) { newValue in
                    model.computerMuted = !newValue
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("音量")
                        .font(.system(size: 14))
                    Spacer()
                    Text(String(format: "%.0f%%", model.computerVolume * 100))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.accent)
                }
                Slider(value: $model.computerVolume, in: 0...1)
                    .tint(Theme.accent)
            }

            Text("这两项控制的是电脑那边的播放：开关决定电脑放不放手机传来的声音，音量滑杆决定放多大声。和电脑端侧栏里的是同一份状态。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(model.computerStatusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 卡片里的小标题
    private func sectionLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
    }

}

// MARK: - 小组件

/// 带标题的卡片容器
struct Card<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// 连接状态标签
struct StatusBadge: View {
    let connected: Bool

    var body: some View {
        Text(label)
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        connected ? "已连接" : "未连接"
    }

    private var color: Color {
        connected ? Theme.accent : .secondary
    }
}

/// 「标题 - 值」一行
struct InfoRow: View {
    let title: String
    let value: String
    var valueColor: Color?

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 14))
            Spacer()
            Text(value)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(valueColor ?? .secondary)
        }
    }
}
