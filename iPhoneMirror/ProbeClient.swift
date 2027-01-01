import Foundation
import Network

/// 状态探测连接
///
/// 系统广播模式下，画面由广播扩展独占上传，App 这边没有上传连接，
/// 于是不知道「电脑在不在」「画面上没上」——以前界面完全没有反馈，
/// 用户只能对着一个不动的界面猜。
///
/// 这个类会另开一条**只查状态、不推画面**的 TCP 连接，定期问一次接收端：
/// 有没有 iPhone 接入、画面是不是新鲜的。接收端会把这条连接从设备列表里
/// 摘掉，不会干扰正常投屏，也不会出现在「设备」列表里。
final class ProbeClient {

    /// 收到答复时的回调（主线程）
    var onStatus: ((ProbeAckPayload) -> Void)?
    /// 连接状态变化时的回调（主线程）：true = 已连上
    var onConnectionChange: ((Bool) -> Void)?
    /// 收到电脑端下发的控制指令时的回调（主线程）
    var onCommand: ((CmdPayload) -> Void)?
    /// 提供手机当前的声音状态（随探测包一起发给电脑端）
    var stateProvider: (() -> ProbeQueryPayload)?

    private let queue = DispatchQueue(label: "com.screenmirroring.probe")
    private var client: StreamClient?
    private var timer: DispatchSourceTimer?
    private var endpoint: NWEndpoint?
    /// 上次尝试连接的地址（失败后按它重试）
    private var retryDelay: Double = 1

    /// 开始探测
    func start(endpoint: NWEndpoint) {
        stop()
        self.endpoint = endpoint
        openClient(endpoint: endpoint)
    }

    /// 停止探测
    func stop() {
        timer?.cancel()
        timer = nil
        if let client {
            client.onStateChange = nil
            client.onCommand = nil
            client.onProbeAck = nil
            client.disconnect()
        }
        client = nil
        endpoint = nil
    }

    /// 往电脑端发一条控制指令
    ///
    /// - Returns: 连接可用时返回 true（命令已发出）
    func sendCommand(_ cmd: CmdPayload) -> Bool {
        guard let client, client.currentState == .connected else { return false }
        client.sendCommand(cmd)
        return true
    }

    /// 探测连接是不是已经开着
    var isActive: Bool { client != nil }

    private func openClient(endpoint: NWEndpoint) {
        let client = StreamClient(endpoint: endpoint)
        client.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .connected:
                self.retryDelay = 1
                DispatchQueue.main.async { self.onConnectionChange?(true) }
                self.sendProbe()
                self.startTimer()
            case .failed:
                DispatchQueue.main.async { self.onConnectionChange?(false) }
                self.scheduleRetry()
            default:
                break
            }
        }
        client.onProbeAck = { [weak self] ack in
            self?.onStatus?(ack)
        }
        client.onCommand = { [weak self] cmd in
            DispatchQueue.main.async { self?.onCommand?(cmd) }
        }
        self.client = client
        client.connect()
    }

    /// 问一次电脑端的状态（顺带报上手机当前的声音状态）
    ///
    /// 状态要在主线程读：要碰 MPVolumeView 里的音量滑块，
    /// 那是 UIKit 的东西，不能在后台队列上访问。
    private func sendProbe() {
        if Thread.isMainThread {
            sendProbeNow()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.sendProbeNow()
            }
        }
    }

    private func sendProbeNow() {
        let query = stateProvider?() ?? ProbeQueryPayload()
        // 这几个字段都要带上：少了 actualMuted，电脑端会一直认为「静音没生效」
        client?.sendProbe(muted: query.muted,
                          volume: query.volume,
                          actualMuted: query.actualMuted,
                          diagnostics: query.diagnostics)
    }

    /// 每 2 秒问一次状态
    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            self?.sendProbe()
        }
        timer.resume()
        self.timer = timer
    }

    /// 连不上时退避重试
    private func scheduleRetry() {
        timer?.cancel()
        timer = nil
        guard let endpoint else { return }
        queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self, self.endpoint != nil else { return }
            self.retryDelay = min(5, self.retryDelay + 1)
            self.openClient(endpoint: endpoint)
        }
    }
}
