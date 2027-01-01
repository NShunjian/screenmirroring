import Foundation
import AppKit
import CoreGraphics
import Network

/// 镜像画布：收到新帧时由服务端主动触发重绘，不依赖 SwiftUI 的更新节奏
protocol MirrorCanvasTarget: AnyObject {
    func mirrorNeedsRedisplay()
}

/// 一个已连接的投屏客户端（iPhone）
final class MirrorClient: ObservableObject, Identifiable {
    /// 是否已经保存过调试用原始帧（只存第一帧）
    let id = UUID()
    let connection: NWConnection
    let decoder = WireDecoder()

    private let lock = NSLock()
    /// H.264 解码器（只在 H.264 模式下使用）
    private let videoDecoder = H264Decoder()
    /// 音频播放器（手机端送来的 App 声音）
    let audioPlayer = AudioPlayer()

    private var _deviceName = "iPhone"
    private var _portraitWidth = 0
    private var _portraitHeight = 0
    private var _stats = StatsPayload()
    private var _image: CGImage?
    private var _frameCount = 0
    private var _bytesThisSecond = 0
    private var _byteRate: Double = 0
    private var _rateWindowStart = Date()
    private var _localFps: Double = 0
    private var _framesThisSecond = 0
    private var _videoWidth = 0
    private var _videoHeight = 0
    private var _latencyMs: Double?
    private var _connectedAt = Date()
    private var _peerAddress = ""
    private var _hasHello = false
    private var _frameFailureCount = 0
    private var _lastFrameAt = Date.distantPast
    private var _codec = "jpeg"
    /// 手机端上报的画面旋转角度
    private var _rotation = 0
    private weak var _canvas: (any MirrorCanvasTarget)?

    /// 画面超时阈值（秒）
    ///
    /// 手机锁屏时 iOS 会终止系统广播，帧会突然停住（连接可能还挂着）。
    /// 超过这个时间没有新帧，就认为画面已经停了，画布不再显示那一帧。
    static let frameTimeout: TimeInterval = 3

    init(connection: NWConnection) {
        self.connection = connection
    }

    var deviceName: String { lock.withLock { _deviceName } }
    var portraitSize: CGSize { lock.withLock { CGSize(width: _portraitWidth, height: _portraitHeight) } }
    var stats: StatsPayload { lock.withLock { _stats } }
    var image: CGImage? { lock.withLock { _image } }
    /// 画面是否还新鲜：有画面，且最近一帧在超时阈值内
    ///
    /// 手机锁屏或停止广播后帧会停住（连接可能还挂着），这时不再显示最后那一帧。
    var hasFreshFrame: Bool {
        lock.withLock {
            guard _image != nil else { return false }
            return Date().timeIntervalSince(_lastFrameAt) < MirrorClient.frameTimeout
        }
    }
    var frameCount: Int { lock.withLock { _frameCount } }
    var byteRate: Double { lock.withLock { _byteRate } }
    var latencyMs: Double? { lock.withLock { _latencyMs } }
    var connectedAt: Date { lock.withLock { _connectedAt } }
    /// 对方（手机）的 IP，便于排查网络问题
    var peerAddress: String { lock.withLock { _peerAddress } }
    /// 对方（手机）的 IP（不含端口）
    var peerHost: String {
        let address = peerAddress
        guard let colon = address.lastIndex(of: ":") else { return address }
        return String(address[address.startIndex..<colon])
    }
    /// 有没有收到过握手（hello）
    ///
    /// 只有广播扩展会先发 hello；App 的「只查状态」探测连接不会。
    /// 用它把「上传连接」和「探测连接」区分开。
    var hasHello: Bool { lock.withLock { _hasHello } }
    /// 解码失败的帧数
    var frameFailureCount: Int { lock.withLock { _frameFailureCount } }
    /// 最近一帧到达的时间
    var lastFrameAt: Date { lock.withLock { _lastFrameAt } }
    /// 当前使用的编码：h264 / jpeg
    var codec: String { lock.withLock { _codec } }
    /// H.264 参数集里的画面尺寸（手机端还没上报 stats 时也能显示分辨率）
    var videoSize: CGSize { lock.withLock { CGSize(width: _videoWidth, height: _videoHeight) } }
    /// 本机实测的帧率（手机端没上报 stats 时用它兜底）
    var localFps: Double { lock.withLock { _localFps } }
    /// 手机端上报的画面旋转角度（0 / 90 / 180 / 270）
    var rotation: Int { lock.withLock { _rotation } }

    /// 记录一次解码失败，返回累计失败数
    @discardableResult
    func countFailedFrame() -> Int {
        lock.withLock {
            _frameFailureCount += 1
            return _frameFailureCount
        }
    }

    func updatePeerAddress(_ address: String) {
        lock.withLock { _peerAddress = address }
    }

    func updateHello(_ hello: HelloPayload) {
        lock.withLock {
            _hasHello = true
            _deviceName = hello.device.isEmpty ? "iPhone" : hello.device
            _portraitWidth = hello.portraitWidth
            _portraitHeight = hello.portraitHeight
            _rotation = hello.orientation
            if !hello.codec.isEmpty { _codec = hello.codec }
        }
    }

    /// 收到 H.264 参数集：重建解码器
    func updateVideoConfig(_ config: VideoConfigPayload) -> Bool {
        lock.withLock {
            _codec = "h264"
            _videoWidth = config.width
            _videoHeight = config.height
        }
        return videoDecoder.configure(config)
    }

    /// 解码并显示一帧 H.264
    func handleVideoFrame(_ sample: Data) {
        guard let image = videoDecoder.decode(sample: sample) else {
            // 解码器刚建好时会主动丢掉非关键帧，等一个 IDR 到位。
            // 这不是失败，不该计入失败帧数。
            if videoDecoder.isWaitingForKeyFrame {
                return
            }
            let failed = countFailedFrame()
            // 前几次失败要打日志：否则「一帧都解不出来」在界面上完全看不出来
            if failed <= 3 {
                NSLog("[投屏] H.264 帧解码失败（第 %d 帧，%d 字节）", failed, sample.count)
            }
            return
        }
        let count = frameCount + 1
        updateImage(image, byteCount: sample.count)
        if count == 1 {
            NSLog("[投屏] 收到首帧 H.264：%d×%d，%d 字节", image.width, image.height, sample.count)
        } else if count % 30 == 0 {
            NSLog("[投屏] 已解码 %d 帧 H.264", count)
        }
    }

    func updateStats(_ stats: StatsPayload) {
        lock.withLock { _stats = stats }
    }

    // MARK: - 音频

    /// 收到音频参数：格式变了就重建播放队列
    func updateAudioConfig(_ format: AudioFormatInfo) {
        audioPlayer.setFormat(format)
    }

    /// 收到一段音频
    func handleAudioChunk(_ chunk: AudioChunk) {
        audioPlayer.enqueue(chunk)
    }

    func updateImage(_ image: CGImage, byteCount: Int) {
        // 调试用：把解码出来的原始画面（未经任何旋转）存成 PNG，
        // 用来确认「方向问题」到底出在手机端还是电脑端。
        // 用法：SCREENMIRROR_DEBUG_SAVE_FRAME=/tmp/raw.png 启动接收端。
        // 每 10 帧覆盖一次，文件里始终是最新画面。
        if let path = ProcessInfo.processInfo.environment["SCREENMIRROR_DEBUG_SAVE_FRAME"] {
            let count = lock.withLock { _frameCount + 1 }
            if count % 10 == 1 {
                let rep = NSBitmapImageRep(cgImage: image)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                }
            }
        }
        var canvas: (any MirrorCanvasTarget)?
        lock.withLock {
            _image = image
            _frameCount += 1
            _lastFrameAt = Date()
            _bytesThisSecond += byteCount
            _framesThisSecond += 1
            canvas = _canvas
            let now = Date()
            let elapsed = now.timeIntervalSince(_rateWindowStart)
            if elapsed >= 1.0 {
                _byteRate = Double(_bytesThisSecond) / elapsed
                _localFps = Double(_framesThisSecond) / elapsed
                _bytesThisSecond = 0
                _framesThisSecond = 0
                _rateWindowStart = now
            }
        }
        // 有新画面就立刻重绘，不等界面刷新周期
        canvas?.mirrorNeedsRedisplay()
    }

    /// 绑定镜像画布（弱引用，画布销毁后自动失效）
    func attachCanvas(_ canvas: (any MirrorCanvasTarget)?) {
        lock.withLock { _canvas = canvas }
    }

    func updateLatency(_ ms: Double) {
        lock.withLock { _latencyMs = ms }
    }
}

extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
