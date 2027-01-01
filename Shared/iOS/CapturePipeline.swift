import Foundation
import CoreMedia
import CoreVideo
import ImageIO
import ReplayKit

/// 画面编码方式
enum VideoCodec: String, CaseIterable, Identifiable, Equatable {
    /// VideoToolbox 硬件 H.264（默认）
    case h264
    /// 逐帧 JPEG，兼容老版本电脑端
    case jpeg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .h264: return "H.264"
        case .jpeg: return "JPEG 兼容"
        }
    }

    var detail: String {
        switch self {
        case .h264:
            return "硬件编码：带宽约为 JPEG 的十分之一，帧率更高，也更省电。"
        case .jpeg:
            return "兼容模式：一帧一张 JPEG，占带宽大、帧率低，仅在电脑端不支持 H.264 时使用。"
        }
    }

    /// 线路协议里用的名字（写进 hello 的 codec 字段）
    var wireName: String { rawValue }
}

/// 管线输出的一帧（已编码）
enum EncodedOutput {
    /// JPEG 帧（兼容老协议）
    case jpeg(EncodedFrame)
    /// H.264 帧（AVCC 访问单元）
    case video(EncodedVideoFrame)
}

/// ReplayKit 采样缓冲的方向
///
/// ReplayKit 把画面方向放在采样缓冲的附件里（官方键 `RPVideoSampleOrientationKey`），
/// 内容是 `CGImagePropertyOrientation`。系统广播模式下这个方向经常是「倒的」，
/// 所以必须读出来告诉电脑端旋转多少度，否则画面是反的。
enum SampleRotation {
    /// 采样缓冲需要的旋转角度：0 / 90 / 180 / 270
    static func degrees(of sampleBuffer: CMSampleBuffer) -> Int {
        guard let attachment = CMGetAttachment(
                sampleBuffer,
                key: RPVideoSampleOrientationKey as CFString,
                attachmentModeOut: nil
            ),
            let number = attachment as? NSNumber else { return 0 }
        switch CGImagePropertyOrientation(rawValue: UInt32(number.intValue)) {
        case .down: return 180
        case .right: return 90
        case .left: return 270
        case .downMirrored: return 180
        case .rightMirrored: return 90
        case .leftMirrored: return 270
        default: return 0
        }
    }
}

/// CVPixelBuffer 本身不是 Sendable，但在生产者仍在写入时只读使用是安全的
private struct SendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

/// 采集处理管线：ReplayKit 采样缓冲 → 限帧 → 缩放 → 编码
///
/// App 端（startCapture）与广播扩展（BroadcastProcessor）共用同一套逻辑。
/// 编码方式由 `Config.codec` 决定：H.264（硬件编码）或 JPEG（兼容模式）。
final class CapturePipeline {
    struct Config: Equatable {
        var fps: Int = 15          // 目标帧率
        var maxWidth: Int = 720    // 帧宽度上限（像素）
        var quality: Double = 0.6  // 画质（JPEG 下是压缩质量，H.264 下映射成码率）
        var codec: VideoCodec = .h264
    }

    private let encoder = FrameEncoder()
    private let videoEncoder = H264Encoder()
    private let encodeQueue = DispatchQueue(label: "com.screenmirroring.encode", qos: .userInitiated)
    private let lock = NSLock()
    private var config = Config()
    private var lastEmitTime: CFTimeInterval = 0
    private var lastPTS: CFTimeInterval?
    private var frameCount = 0
    private var fpsWindowStart: CFTimeInterval = 0
    private var measuredFps: Double = 0
    /// 上一次同步给 H.264 编码器的参数（只在编码队列上访问）
    private var appliedVideoConfig: H264Encoder.Config?

    /// 编码好的一帧（主线程回调）
    var onFrame: ((EncodedOutput) -> Void)?
    /// H.264 参数集变化（主线程回调），电脑端要靠它重建解码器
    var onVideoFormat: ((VideoFormat) -> Void)?
    var onFps: ((Double) -> Void)?

    init() {
        videoEncoder.onFormat = { [weak self] format in
            self?.deliver(format: format)
        }
        videoEncoder.onFrame = { [weak self] frame in
            self?.deliver(frame: .video(frame))
        }
    }

    func update(_ newConfig: Config) {
        lock.lock()
        let old = config
        config = newConfig
        lock.unlock()

        // 切回 H.264 时清掉参数集状态，下次编码会重新给出 SPS/PPS
        if newConfig.codec == .h264, old.codec != .h264 {
            videoEncoder.reset()
        }
    }

    func currentConfig() -> Config {
        lock.lock()
        defer { lock.unlock() }
        return config
    }

    /// 要求下一帧编成关键帧（IDR）
    ///
    /// 电脑端每次重连都会新建解码器，手里没有参考帧，
    /// 这时候先收到 P 帧会解出一片绿噪声。调用这个方法后，
    /// 下一帧就会是 IDR，电脑端立刻能出画面。
    func requestKeyFrame() {
        videoEncoder.requestKeyFrame()
    }

    /// 收到一帧视频采样时调用
    func handle(_ sampleBuffer: CMSampleBuffer) {
        // CMSampleBufferDataIsReady 自 iOS 4 起可用（旧的 CMSampleBufferGetDataReady 已在 iOS 18 SDK 移除）
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let now = CFAbsoluteTimeGetCurrent()
        let minInterval = 1.0 / Double(max(1, currentConfig().fps))

        // 用采样缓冲自身的时间戳做限帧，时间戳异常时回退到墙钟
        if let last = lastPTS, pts > last {
            if pts - last < minInterval { return }
        } else {
            if lastEmitTime > 0, now - lastEmitTime < minInterval { return }
        }
        lastPTS = pts
        lastEmitTime = now

        let cfg = currentConfig()
        let boxed = SendablePixelBuffer(pixelBuffer)
        encodeQueue.async { [weak self] in
            guard let self else { return }
            switch cfg.codec {
            case .jpeg:
                guard let frame = self.encoder.encode(pixelBuffer: boxed.buffer, maxWidth: cfg.maxWidth, quality: cfg.quality) else { return }
                self.updateFps()
                self.deliver(frame: .jpeg(frame))
            case .h264:
                // 参数没变就不重复设置会话属性
                let videoConfig = H264Encoder.Config(fps: cfg.fps, maxWidth: cfg.maxWidth, quality: cfg.quality)
                if self.appliedVideoConfig != videoConfig {
                    self.appliedVideoConfig = videoConfig
                    self.videoEncoder.update(videoConfig)
                }
                self.videoEncoder.encode(pixelBuffer: boxed.buffer)
                self.updateFps()
            }
        }
    }

    // MARK: - 输出

    private func deliver(frame: EncodedOutput) {
        DispatchQueue.main.async { [weak self] in
            self?.onFrame?(frame)
        }
    }

    private func deliver(format: VideoFormat) {
        DispatchQueue.main.async { [weak self] in
            self?.onVideoFormat?(format)
        }
    }

    private func updateFps() {
        lock.lock()
        defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        frameCount += 1
        if fpsWindowStart == 0 {
            fpsWindowStart = now
        } else if now - fpsWindowStart >= 1.0 {
            measuredFps = Double(frameCount) / (now - fpsWindowStart)
            frameCount = 0
            fpsWindowStart = now
            let value = measuredFps
            DispatchQueue.main.async { self.onFps?(value) }
        }
    }
}
