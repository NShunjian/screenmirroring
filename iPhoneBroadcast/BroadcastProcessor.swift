import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Network
import ReplayKit
import UIKit

// ============================================================================
//  系统广播上传扩展
// ============================================================================

/// 系统广播上传扩展
///
/// 职责：扫描局域网里的 Mac 接收端 → 建立 TCP 连接 → 把 ReplayKit 推送的屏幕采样编码成 JPEG 上传。
/// 扩展由系统在后台拉起，不依赖 App 是否在前台，因此切到其它 App 甚至锁屏时仍能继续投屏。
///
/// 注意：iOS 18 的 SDK 里已经没有 `RPBroadcastProcessor`（上传模式的老基类），
/// 官方替代是 `RPBroadcastSampleHandler` + Info.plist 里 `RPBroadcastProcessModeSampleBuffer`。
/// 类名仍保持 `BroadcastProcessor`，与 Info.plist 里的 `$(PRODUCT_MODULE_NAME).BroadcastProcessor` 对应。
final class BroadcastProcessor: RPBroadcastSampleHandler {

    // MARK: - 内部状态

    private let pipeline = CapturePipeline()
    private let queue = DispatchQueue(label: "com.screenmirroring.broadcast")
    /// 音频发送器（App 声音 → 电脑）
    private lazy var audioSender = AudioSender { [weak self] in self?.client }

    private var client: StreamClient?
    private var browser: NWBrowser?
    private var retryTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?

    /// 扫描到的接收端：服务名 → 服务端点
    private var endpoints: [String: NWEndpoint] = [:]
    /// 当前正在尝试连接的接收端
    private var currentEndpoint: NWEndpoint?
    /// 连接是否已经建立
    private var connected = false
    /// 是否已经发送过 hello
    private var helloSent = false
    /// 广播是否已经结束
    private var finished = false

    /// 上次连成功过的接收端地址（电脑端重启后 IP 通常不变，可以直接连）
    private var cachedHost: String?
    /// 最近一次尝试连接的接收端地址（连上后记下来，下次直接用）
    private var lastHost: String?
    /// 连续连接失败次数（超过上限就换一个地址重新找）
    private var connectFailures = 0

    private var portraitWidth = 0
    private var portraitHeight = 0
    /// 画面需要旋转的角度（0 / 90 / 180 / 270），从采样缓冲里读出来
    private var frameRotation = 0
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastBytes = 0
    private var lastEncodeMs: Double = 0
    private var fpsValue: Double = 0
    /// 最近一次的 H.264 参数集（重连后要重发）
    private var lastVideoFormat: VideoFormat?
    /// 已编码帧数（写日志用）
    private var frameCount = 0
    /// 网段扫描是否在进行中
    private var scanInProgress = false
    /// 上次网段扫描的时间（避免频繁扫描）
    private var lastScanTime: Date = .distantPast
    /// 最后一次成功发出数据的时间（看门狗用）
    private var lastActivity: Date = Date()
    /// 最后一次发起连接的时间（连接超时熔断用）
    private var lastConnectAttempt: Date = .distantPast

    // MARK: - RPBroadcastSampleHandler

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        NSLog("[投屏广播] 广播已启动")
        BroadcastLog.write("广播已启动")
        finished = false
        connected = false
        helloSent = false

        // 广播扩展默认走 H.264 硬编
        pipeline.update(CapturePipeline.Config(fps: 15, maxWidth: 720, quality: 0.6, codec: .h264))
        pipeline.onFrame = { [weak self] frame in
            self?.handle(output: frame)
        }
        pipeline.onVideoFormat = { [weak self] format in
            self?.handle(videoFormat: format)
        }
        pipeline.onFps = { [weak self] value in
            guard let self else { return }
            self.queue.async { self.fpsValue = value }
        }

        startDiscovery()
        loadCachedHost()
        startRetryTimer()
        startStatsTimer()
    }

    /// 读出上次连成功过的接收端地址
    ///
    /// 电脑端重启后 IP 通常不变，用它直连可以跳过整个网段扫描（毫秒级）。
    /// 以前电脑端一重启，扩展要扫十几秒网段才能接上。
    private func loadCachedHost() {
        cachedHost = SubnetScanner.cachedHost()
        if let host = cachedHost {
            BroadcastLog.write("上次连过的接收端：\(host)")
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with bufferType: RPSampleBufferType) {
        switch bufferType {
        case .video:
            updatePortraitSize(from: sampleBuffer)
            pipeline.handle(sampleBuffer)
        case .audioApp:
            // App / 系统声音（手机里播放的视频的声音）
            audioSender.send(sampleBuffer: sampleBuffer)
        case .audioMic:
            // 麦克风：这次不做，忽略
            break
        default:
            break
        }
    }

    override func broadcastFinished() {
        NSLog("[投屏广播] 广播已结束")
        BroadcastLog.write("广播已结束，共编码 \(frameCount) 帧")
        finished = true
        stopStatsTimer()
        stopRetryTimer()
        stopDiscovery()
        disconnect()
    }

    // MARK: - 发现接收端

    private func startDiscovery() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Wire.bonjourType, domain: nil), using: params)
        self.browser = browser

        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                NSLog("[投屏广播] 扫描失败：\(error.localizedDescription)")
                BroadcastLog.write("扫描失败：\(error.localizedDescription)")
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var found: [String: NWEndpoint] = [:]
            for result in results {
                // Bonjour 浏览到的结果，端点里带着服务名/类型/域名
                guard case let .service(name, type, domain, interface) = result.endpoint else { continue }
                found[name] = .service(name: name, type: type, domain: domain, interface: interface)
            }
            BroadcastLog.write("扫描结果：\(found.keys.sorted())")
            self.queue.async {
                self.endpoints = found
                if found.isEmpty {
                    NSLog("[投屏广播] 暂时没有发现接收端，继续等待")
                    BroadcastLog.write("暂时没有发现接收端，继续等待")
                }
            }
        }
        browser.start(queue: queue)
    }

    private func stopDiscovery() {
        browser?.cancel()
        browser = nil
        endpoints.removeAll()
        currentEndpoint = nil
    }

    // MARK: - 连接

    private func startRetryTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 2)
        timer.setEventHandler { [weak self] in
            self?.ensureConnected()
        }
        timer.resume()
        retryTimer = timer
    }

    private func stopRetryTimer() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    /// 持续尝试连接：电脑端可能还没启动，所以不能只试一次就放弃
    private func ensureConnected() {
        guard !finished else { return }

        // 看门狗 1：状态还停在「连接中」，但迟迟既没连上也没报错
        // （例如电脑端刚好重启、旧连接收到 RST、新的 SYN 被吞掉）。
        // 这种情况下必须主动拆掉重建，否则会永远卡在 connecting 状态、再也不重试。
        if let client, client.currentState == .connecting {
            if Date().timeIntervalSince(lastConnectAttempt) > 5 {
                BroadcastLog.write("连接尝试超过 5 秒没有结果，重建连接")
                client.onStateChange = nil
                client.disconnect()
                self.client = nil
                connected = false
                currentEndpoint = nil
            } else {
                return
            }
        }

        // 看门狗 2：连接看起来还在，但很久没有成功发出数据，
        // 说明对端其实已经不在了（例如电脑端重启），socket 不会立刻报错，
        // 所以这里主动拆掉重建。
        if connected, Date().timeIntervalSince(lastActivity) > 10 {
            BroadcastLog.write("连接已 \(Int(Date().timeIntervalSince(lastActivity))) 秒没有成功发送，重建连接")
            client?.onStateChange = nil
            client?.disconnect()
            client = nil
            connected = false
            currentEndpoint = nil
        }

        guard !connected else { return }

        // 优先用上次连成功的地址直连：电脑端刚重启时毫秒级就能接上
        if let host = cachedHost {
            connect(toHost: host)
            return
        }

        if let endpoint = currentEndpoint ?? endpoints.values.first {
            connect(to: endpoint)
            return
        }
        // Bonjour 扫不到接收端：扩展沙盒里没有组播权限，
        // 退回到扫本机网段（单播 TCP），这条路不需要任何特权权限。
        scanForReceiverIfNeeded()
    }

    /// 连到某个明确的地址（来自状态信标或缓存）
    private func connect(toHost host: String) {
        guard let port = NWEndpoint.Port(rawValue: Wire.port) else { return }
        lastHost = host
        connect(to: .hostPort(host: NWEndpoint.Host(host), port: port))
    }

    /// 网段扫描兜底：找出本机网段里开着投屏端口的接收端
    private func scanForReceiverIfNeeded() {
        if scanInProgress { return }
        if Date().timeIntervalSince(lastScanTime) < 5 { return }

        scanInProgress = true
        lastScanTime = Date()
        BroadcastLog.write("开始扫描本机网段找接收端")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 扫描时优先试上次连成功的地址
            let preferred = SubnetScanner.cachedHost().map { [$0] } ?? []
            let host = SubnetScanner.findReceiver(port: Wire.port, preferred: preferred)
            self?.queue.async {
                guard let self else { return }
                self.scanInProgress = false
                if let host {
                    BroadcastLog.write("网段扫描命中接收端：\(host)")
                    let endpoint = NWEndpoint.hostPort(
                        host: NWEndpoint.Host(host),
                        port: NWEndpoint.Port(rawValue: Wire.port)!
                    )
                    self.connect(to: endpoint)
                } else {
                    BroadcastLog.write("网段扫描没有找到接收端，稍后重试")
                }
            }
        }
    }

    private func connect(to endpoint: NWEndpoint) {
        currentEndpoint = endpoint
        lastConnectAttempt = Date()
        BroadcastLog.write("开始连接接收端：\(endpoint)")

        if let old = client {
            old.onStateChange = nil
            old.onCommand = nil
            old.disconnect()
        }

        let client = StreamClient(endpoint: endpoint)
        client.onStateChange = { [weak self] state in
            guard let self else { return }
            self.queue.async {
                switch state {
                case .connected:
                    self.connected = true
                    self.connectFailures = 0
                    self.lastActivity = Date()
                    // 记住这次连上的地址，下次直接用它（电脑端重启后 IP 通常不变）
                    if let host = self.lastHost {
                        SubnetScanner.remember(host: host)
                    }
                    BroadcastLog.write("连接成功")
                    self.sendHello()
                    // 电脑端重连后要重新拿到参数集，否则解不出第一帧
                    self.sendVideoConfigIfNeeded()
                    // 电脑端每次重连都会新建解码器，手里没有参考帧。
                    // 主动要一个关键帧，否则第一帧可能是 P 帧，电脑端会解出绿屏。
                    self.pipeline.requestKeyFrame()
                    // 电脑端换了新的客户端，音频参数集要重新发一遍
                    self.audioSender.prepareForNewConnection()
                case .failed(let reason):
                    NSLog("[投屏广播] 连接失败：\(reason)，稍后重试")
                    BroadcastLog.write("连接失败：\(reason)")
                    self.connected = false
                    self.connectFailures += 1
                    if self.connectFailures >= 3 {
                        // 这个地址连不上（电脑换了 IP？），换一个地址重新找
                        self.connectFailures = 0
                        self.currentEndpoint = nil
                        self.cachedHost = nil
                        BroadcastLog.write("连续连接失败 3 次，放弃当前地址重新查找")
                    }
                case .idle:
                    self.connected = false
                case .connecting:
                    break
                }
            }
        }
        client.onSendOK = { [weak self] in
            guard let self else { return }
            self.queue.async { self.lastActivity = Date() }
        }
        client.onCommand = { [weak self] cmd in
            guard let self else { return }
            self.queue.async { self.apply(cmd) }
        }
        self.client = client
        client.connect()
    }

    private func disconnect() {
        if let client {
            client.onStateChange = nil
            client.onCommand = nil
            client.disconnect()
        }
        client = nil
        connected = false
    }

    // MARK: - 上传

    private func handle(output: EncodedOutput) {
        switch output {
        case .jpeg(let frame):
            client?.sendFrame(frame.jpeg)
            countFrame(width: frame.width, height: frame.height, bytes: frame.jpeg.count)
            queue.async { [weak self] in
                guard let self else { return }
                self.lastWidth = frame.width
                self.lastHeight = frame.height
                self.lastBytes = frame.jpeg.count
                self.lastEncodeMs = frame.encodeMs
            }
        case .video(let frame):
            // 一条消息就是一帧 AVCC 访问单元
            // 关键帧闸门在 StreamClient 里：连上之后没拿到 IDR 之前一帧都不发
            client?.sendVideoFrame(frame.data, isKeyframe: frame.isKeyframe)
            countFrame(width: frame.width, height: frame.height, bytes: frame.data.count)
            queue.async { [weak self] in
                guard let self else { return }
                self.lastWidth = frame.width
                self.lastHeight = frame.height
                self.lastBytes = frame.data.count
                self.lastEncodeMs = frame.encodeMs
            }
        }
    }

    /// 记录已编码帧数（首帧与每 30 帧写一次日志）
    private func countFrame(width: Int, height: Int, bytes: Int) {
        frameCount += 1
        if frameCount == 1 || frameCount % 30 == 0 {
            BroadcastLog.write("已编码 \(frameCount) 帧，\(width)×\(height)，\(bytes) 字节")
        }
    }

    /// H.264 参数集变化：先存下来，再发给电脑端
    private func handle(videoFormat: VideoFormat) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastVideoFormat = videoFormat
            self.client?.sendVideoConfig(videoFormat.payload)
        }
    }

    /// 把当前参数集发给电脑端
    private func sendVideoConfigIfNeeded() {
        guard let format = lastVideoFormat else { return }
        client?.sendVideoConfig(format.payload)
    }

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.sendStats()
        }
        timer.resume()
        statsTimer = timer
    }

    private func stopStatsTimer() {
        statsTimer?.cancel()
        statsTimer = nil
    }

    private func sendStats() {
        guard connected, let client else { return }
        var stats = StatsPayload()
        stats.fps = fpsValue
        stats.width = lastWidth
        stats.height = lastHeight
        stats.bytes = lastBytes
        stats.encodeMs = lastEncodeMs
        client.sendStats(stats)
    }

    // MARK: - 设备信息

    private func sendHello(force: Bool = false) {
        if portraitWidth == 0 {
            // 还没拿到第一帧，先按主屏尺寸估算
            let bounds = UIScreen.main.bounds
            let scale = UIScreen.main.scale
            portraitWidth = Int(min(bounds.width, bounds.height) * scale)
            portraitHeight = Int(max(bounds.width, bounds.height) * scale)
        }
        guard force || !helloSent else { return }
        helloSent = true

        var hello = HelloPayload()
        hello.device = UIDevice.current.name
        hello.portraitWidth = portraitWidth
        hello.portraitHeight = portraitHeight
        hello.orientation = frameRotation
        hello.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        hello.codec = VideoCodec.h264.wireName
        client?.sendHello(hello)
    }

    /// 用真实采样尺寸修正竖屏分辨率（拿到第一帧后会再补发一次 hello）
    private func updatePortraitSize(from sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let w = min(width, height)
        let h = max(width, height)
        // 画面方向（系统广播模式下常常是倒的，必须读出来告诉电脑端）
        let rotation = SampleRotation.degrees(of: sampleBuffer)

        queue.async { [weak self] in
            guard let self else { return }
            let changed = self.portraitWidth != w || self.portraitHeight != h || self.frameRotation != rotation
            self.portraitWidth = w
            self.portraitHeight = h
            self.frameRotation = rotation
            if changed {
                BroadcastLog.write("画面参数：\(w)×\(h)，需要旋转 \(rotation)°")
            }
            if self.helloSent, changed {
                self.sendHello(force: true)
            }
        }
    }

    // MARK: - 电脑端指令

    private func apply(_ cmd: CmdPayload) {
        switch cmd.action {
        case "setQuality":
            var config = pipeline.currentConfig()
            if let fps = cmd.fps { config.fps = fps }
            if let maxWidth = cmd.maxWidth { config.maxWidth = maxWidth }
            if let quality = cmd.quality { config.quality = quality }
            pipeline.update(config)
            NSLog("[投屏广播] 已应用画质参数：\(config)")
        case "requestKeyFrame":
            // 电脑端解码器刚建好，要一个关键帧
            pipeline.requestKeyFrame()
            BroadcastLog.write("收到电脑端索要关键帧")
        case "stop":
            NSLog("[投屏广播] 收到结束投屏的指令")
            finishBroadcastWithError(
                NSError(
                    domain: "com.screenmirroring.phone.broadcast",
                    code: 0,
                    userInfo: [NSLocalizedDescriptionKey: "投屏已结束"]
                )
            )
        default:
            break
        }
    }
}
