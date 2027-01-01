import Foundation
import Network

/// iPhone 端的上传连接（TCP）
///
/// 行为要点：
/// - 发送采用「在途一帧」策略：上一帧没发完就丢新帧，避免延迟堆积。
/// - 接收 Mac 下发的控制指令（画质/帧率/停止）与测延迟请求。
final class StreamClient {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    private let endpoint: NWEndpoint
    private let queue = DispatchQueue(label: "com.screenmirroring.client")
    private var connection: NWConnection?
    private let decoder = WireDecoder()

    private var frameInFlight = false
    private var state: State = .idle
    /// 还在等关键帧（只在发送队列上访问）
    ///
    /// 电脑端每次重连都会新建 H.264 解码器，手里没有任何参考帧。
    /// 这时候先喂进去一个 P 帧，解码器会「解出来」，但解出来的是一片绿噪声，
    /// 等下一个 IDR 到了才恢复正常——这就是「连接后短暂绿屏」的成因。
    ///
    /// 所以连上之后先等一个 IDR，再往外发帧。
    private var awaitingKeyFrame = true

    var onStateChange: ((State) -> Void)?
    var onCommand: ((CmdPayload) -> Void)?
    var onLatency: ((Double) -> Void)?
    /// 一次数据成功发出（用来判断连接是否还活着）
    var onSendOK: (() -> Void)?
    /// 收到接收端的状态答复（只有探测连接会收到）
    var onProbeAck: ((ProbeAckPayload) -> Void)?

    /// 直接连接 Bonjour 服务（系统负责解析），或用 IP + 端口
    init(endpoint: NWEndpoint) {
        self.endpoint = endpoint
    }

    convenience init(host: String, port: UInt16 = Wire.port) {
        self.init(endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!))
    }

    var currentState: State { queue.sync { state } }

    func connect() {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardown()
            self.setState(.connecting)

            let endpoint = self.endpoint
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let conn = NWConnection(to: endpoint, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.setState(.connected)
                    self.receiveLoop(on: conn)
                case .failed(let error):
                    self.setState(.failed(error.localizedDescription))
                case .cancelled:
                    self.setState(.idle)
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            self?.teardown()
            self?.setState(.idle)
        }
    }

    private func teardown() {
        connection?.cancel()
        connection = nil
        frameInFlight = false
    }

    private func setState(_ newState: State) {
        queue.async { [weak self] in
            guard let self, self.state != newState else { return }
            self.state = newState
            // 刚连上电脑端：先等一个关键帧再发画面，否则电脑端会解出绿屏
            if newState == .connected {
                self.awaitingKeyFrame = true
            }
            DispatchQueue.main.async { self.onStateChange?(newState) }
        }
    }

    // MARK: - 发送

    func sendHello(_ payload: HelloPayload) {
        send(Wire.encodeJSON(.hello, payload))
    }

    func sendStats(_ payload: StatsPayload) {
        send(Wire.encodeJSON(.stats, payload))
    }

    /// 发送一帧 JPEG。上一帧未发完时直接丢弃，保持低延迟。
    func sendFrame(_ jpeg: Data) {
        queue.async { [weak self] in
            guard let self, self.state == .connected, !self.frameInFlight else { return }
            self.frameInFlight = true
            let packet = Wire.encode(.frame, jpeg)
            self.connection?.send(content: packet, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.queue.async { self.frameInFlight = false }
                if error != nil {
                    self.setState(.failed(error?.localizedDescription ?? "发送失败"))
                }
            })
        }
    }

    /// 发送 H.264 参数集（宽高 + SPS + PPS）
    ///
    /// 必须在对应的视频帧之前发出，电脑端要靠它重建解码器。
    func sendVideoConfig(_ payload: VideoConfigPayload) {
        send(Wire.encode(.videoConfig, payload.encode()))
    }

    /// 发送音频参数（采样率 / 声道 / 位深 / 格式标志）
    ///
    /// 格式变了才发一次，电脑端靠它重建 AudioQueue 的输入格式。
    func sendAudioConfig(_ info: AudioFormatInfo) {
        send(Wire.encode(.audioConfig, info.encode()))
    }

    /// 发送一段 PCM 音频
    ///
    /// 带时间戳是为了让电脑端按时间轴排队播放：
    /// App 声音在系统广播里是一段一段来的，中间可能空几秒，
    /// 电脑端按时间戳补静音，听起来才连续。
    func sendAudioChunk(_ chunk: AudioChunk) {
        send(Wire.encode(.audio, chunk.encode()))
    }

    /// 发送一帧 H.264
    ///
    /// payload 就是一整个 AVCC 访问单元的原始字节，一条消息 = 一帧。
    /// H.264 帧之间有前后依赖，丢帧会导致花屏，所以这里不像 JPEG 那样
    /// 「上一帧没发完就丢新帧」，只保证顺序发出。
    ///
    /// - Parameter isKeyframe: 这一帧是不是 IDR。连接刚建立、还没发出过
    ///   关键帧时，非关键帧会被直接丢掉（电脑端没有参考帧，解出来是绿屏）。
    func sendVideoFrame(_ data: Data, isKeyframe: Bool) {
        queue.async { [weak self] in
            guard let self, let conn = self.connection, self.state == .connected else { return }
            if self.awaitingKeyFrame {
                guard isKeyframe else { return }
                self.awaitingKeyFrame = false
            }
            conn.send(content: Wire.encode(.videoFrame, data), completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.setState(.failed(error.localizedDescription))
                } else {
                    self?.onSendOK?()
                }
            })
        }
    }

    func send(_ data: Data) {
        queue.async { [weak self] in
            guard let self, let conn = self.connection, self.state == .connected else { return }
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.setState(.failed(error.localizedDescription))
                } else {
                    self?.onSendOK?()
                }
            })
        }
    }

    /// 问接收端「现在什么状态」
    ///
    /// 这条连接不传画面，接收端会把它当成「状态探测」处理，
    /// 不会在设备列表里显示出来。
    ///
    /// 顺带把手机当前的声音状态带上去，接收端就能显示
    /// 「手机现在是不是静音的」，不用反过来问。
    ///
    /// ⚠️ `actualMuted` 和 `diagnostics` 一定要带上：
    /// 少了 `actualMuted`，电脑端就永远只能认为「静音没生效」，
    /// 哪怕手机的系统音量真的已经是 0 了。
    func sendProbe(muted: Bool? = nil, volume: Double? = nil,
                   actualMuted: Bool? = nil, diagnostics: String? = nil) {
        guard muted != nil || volume != nil else {
            send(Wire.encode(.probe, Data()))
            return
        }
        var query = ProbeQueryPayload()
        query.muted = muted ?? false
        query.volume = volume ?? 1
        if let actualMuted { query.actualMuted = actualMuted }
        query.diagnostics = diagnostics
        send(Wire.encodeJSON(.probe, query))
    }

    /// 发一条控制指令给接收端
    ///
    /// TCP 是全双工的，这条命令走的是同一条连接：接收端也能反向控制手机。
    func sendCommand(_ cmd: CmdPayload) {
        send(Wire.encodeJSON(.cmd, cmd))
    }

    // MARK: - 接收

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let messages = self.decoder.append(data)
                for (type, payload) in messages {
                    self.handle(type: type, payload: payload)
                }
            }
            if error != nil {
                self.setState(.failed(error?.localizedDescription ?? "连接中断"))
                return
            }
            if isComplete {
                self.setState(.idle)
                return
            }
            self.receiveLoop(on: conn)
        }
    }

    private func handle(type: WireType, payload: Data) {
        switch type {
        case .cmd:
            let cmd = (try? JSONDecoder().decode(CmdPayload.self, from: payload)) ?? CmdPayload()
            DispatchQueue.main.async { self.onCommand?(cmd) }
        case .ping:
            let ts = (try? JSONDecoder().decode(TimestampPayload.self, from: payload)) ?? TimestampPayload()
            send(Wire.encodeJSON(.pong, ts))
        case .probeAck:
            let ack = (try? JSONDecoder().decode(ProbeAckPayload.self, from: payload)) ?? ProbeAckPayload()
            DispatchQueue.main.async { self.onProbeAck?(ack) }
        default:
            break
        }
    }
}
