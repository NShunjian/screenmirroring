import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// ============================================================================
//  VideoToolbox 硬件 H.264 编码器
//
//  iPhone 端把 ReplayKit 的画面用硬编压成 H.264 再上传，
//  带宽比逐帧 JPEG 小一个数量级，帧率也更高，手机更省电。
//
//  - 输入：ReplayKit 推过来的像素缓冲（BGRA / 420f / 420v 都吃得下）
//  - 处理：CoreImage 缩放到目标尺寸，并统一转成 420f
//          （VideoToolbox 的 H.264 编码器只接受 420 系列）
//  - 输出：AVCC 访问单元（4 字节长度前缀的 NAL 序列），一条消息就是一帧
//
//  线程模型：
//  - encode(pixelBuffer:) 由采集管线的编码队列调用（单线程）
//  - onFrame / onFormat 在 VideoToolbox 的回调线程上触发
// ============================================================================

// MARK: - 参数集与编码结果

/// H.264 流的参数集（宽高 + SPS + PPS）
///
/// 参数集或分辨率一变就必须重新发给电脑端：电脑端要靠它重建解码器，
/// 缺了就一帧都解不出来。
struct VideoFormat: Equatable {
    var width: Int = 0
    var height: Int = 0
    var sps: Data = Data()
    var pps: Data = Data()

    /// 转成线路协议里的参数集消息体
    var payload: VideoConfigPayload {
        var payload = VideoConfigPayload()
        payload.width = width
        payload.height = height
        payload.sps = sps
        payload.pps = pps
        return payload
    }
}

/// 一帧 H.264 编码结果
struct EncodedVideoFrame {
    /// 一个完整的 AVCC 访问单元（4 字节长度前缀的 NAL 序列）
    let data: Data
    let width: Int
    let height: Int
    let encodeMs: Double
    let isKeyframe: Bool
}

// MARK: - 编码器

/// VideoToolbox 硬件 H.264 编码器
///
/// 编码会话在分辨率变化时重建（VideoToolbox 不允许中途改尺寸），
/// 码率/帧率变化则直接改会话属性，不用重建。
final class H264Encoder {

    /// 编码参数
    struct Config: Equatable {
        var fps: Int = 15          // 目标帧率
        var maxWidth: Int = 720    // 帧宽度上限（像素）
        var quality: Double = 0.6  // 画质 0~1，映射成码率
    }

    /// 参数集变化时回调（重建会话或分辨率变化）
    var onFormat: ((VideoFormat) -> Void)?
    /// 编码出一帧时回调（VideoToolbox 的回调线程）
    var onFrame: ((EncodedVideoFrame) -> Void)?

    // MARK: 内部状态

    private let context = CIContext(options: [
        CIContextOption.cacheIntermediates: false,
        CIContextOption.priorityRequestLow: false
    ])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// 保护配置与会话；只在编码队列上持有，回调线程不会碰它
    private let configLock = NSLock()
    private var config = Config()
    /// 已经写进会话属性的配置（变了才重设，省掉每帧的额外调用）
    private var appliedConfig: Config?
    private var session: VTCompressionSession?
    private var sessionWidth = 0
    private var sessionHeight = 0
    private var pixelPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    /// 保护参数集状态（回调线程与 reset() 都会访问）
    private let formatLock = NSLock()
    private var lastFormat: VideoFormat?

    /// 保护「下一帧要强制成关键帧」这个标记
    ///
    /// 这个标记可能从任意线程置位（连接建立时要关键帧、电脑端也会主动要），
    /// 但只在编码队列上被消费，所以要用锁保护。
    private let keyFrameLock = NSLock()
    private var forceKeyFrame = true

    /// 累加的显示时间戳（只在编码队列上访问）
    private var presentationTime = CMTime.zero

    // MARK: 配置

    /// 更新编码参数
    ///
    /// 码率、帧率、关键帧间隔直接改会话属性即可；
    /// 分辨率要等下一帧来了才会重建会话。
    func update(_ newConfig: Config) {
        configLock.lock()
        defer { configLock.unlock() }
        config = newConfig
        if let session {
            applyProperties(to: session, config: newConfig, width: sessionWidth)
            appliedConfig = newConfig
        }
    }

    /// 清掉参数集状态（切换编码方式时调用）
    ///
    /// 下一次编码会重新给出 SPS/PPS，调用方据此重发参数集。
    func reset() {
        formatLock.lock()
        lastFormat = nil
        formatLock.unlock()
    }

    /// 要求下一帧强制编成关键帧（IDR）
    ///
    /// 什么时候需要：
    /// - 刚连上电脑端：电脑端每次重连都会新建解码器，手里没有参考帧，
    ///   这时候喂进去 P 帧会解出一片绿噪声，必须先给一个 IDR。
    /// - 电脑端解码器重建后主动索要。
    ///
    /// 这个方法可以从任意线程调用。
    func requestKeyFrame() {
        keyFrameLock.lock()
        forceKeyFrame = true
        keyFrameLock.unlock()
    }

    /// 取走「下一帧要不要强制成关键帧」的标记
    private func takeForceKeyFrame() -> Bool {
        keyFrameLock.lock()
        defer { keyFrameLock.unlock() }
        let value = forceKeyFrame
        forceKeyFrame = false
        return value
    }

    /// 画质（0~1）→ 目标码率（kbps）
    ///
    /// 电脑端下发的 quality 大致在 0.3~0.95 之间，这里按三段折线映射：
    /// 0.3 → 500 kbps，0.6 → 1.5 Mbps，1.0 → 4 Mbps。
    static func baseBitrateKbps(quality: Double) -> Int {
        let q = min(1.0, max(0.0, quality))
        if q <= 0.3 { return 500 }
        if q <= 0.6 { return 500 + Int(((q - 0.3) / 0.3) * 1000) }
        return 1500 + Int(((q - 0.6) / 0.4) * 2500)
    }

    /// 实际使用的码率：以 720 宽为基准，按分辨率再缩放一次
    private func targetBitrateKbps(quality: Double, width: Int) -> Int {
        let base = Self.baseBitrateKbps(quality: quality)
        let factor = min(2.0, max(0.5, Double(max(1, width)) / 720.0))
        return Int((Double(base) * factor).rounded())
    }

    // MARK: 编码

    /// 送入一帧原始像素缓冲
    func encode(pixelBuffer: CVPixelBuffer) {
        let start = CFAbsoluteTimeGetCurrent()

        configLock.lock()
        let cfg = config
        let target = targetSize(for: pixelBuffer, maxWidth: cfg.maxWidth)

        if session == nil || sessionWidth != target.width || sessionHeight != target.height {
            if !makeSession(width: target.width, height: target.height, config: cfg) {
                configLock.unlock()
                return
            }
        } else if let session, appliedConfig != cfg {
            // 参数变了才重设会话属性，避免每帧都调一遍
            applyProperties(to: session, config: cfg, width: target.width)
            appliedConfig = cfg
        }

        guard let session,
              let converted = makeConvertedBuffer(from: pixelBuffer, width: target.width, height: target.height) else {
            configLock.unlock()
            return
        }

        let fps = max(1, cfg.fps)
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        let pts = presentationTime
        presentationTime = CMTimeAdd(presentationTime, duration)
        configLock.unlock()

        // 帧信息通过 sourceFrameRefcon 带回回调线程，避免回调里再去抢锁
        // （VideoToolbox 可能就在调用方的线程上同步回调，抢锁会死锁）
        let context = FrameContext(width: target.width, height: target.height, start: start)
        let contextPointer = Unmanaged.passRetained(context).toOpaque()

        // 需要关键帧时（新建会话、刚连上电脑端、电脑端索要），
        // 把这一帧强制成 IDR，电脑端连上来就能立刻解出画面
        var frameProperties: CFDictionary?
        if takeForceKeyFrame() {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }

        var flags: VTEncodeInfoFlags = []
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: converted,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: contextPointer,
            infoFlagsOut: &flags
        )
        if status != noErr {
            // 编码失败时回调不会来，这里把引用还回去
            Unmanaged<FrameContext>.fromOpaque(contextPointer).release()
            NSLog("[投屏] H.264 编码失败：%d", status)
        }
    }

    /// 目标尺寸：按宽度限制等比缩放，宽高取偶数（H.264 要求）
    private func targetSize(for pixelBuffer: CVPixelBuffer, maxWidth: Int) -> (width: Int, height: Int) {
        let sourceWidth = CVPixelBufferGetWidth(pixelBuffer)
        let sourceHeight = CVPixelBufferGetHeight(pixelBuffer)
        var width = sourceWidth
        var height = sourceHeight
        if maxWidth > 0, sourceWidth > maxWidth {
            let scale = Double(maxWidth) / Double(sourceWidth)
            width = maxWidth
            height = Int((Double(sourceHeight) * scale).rounded())
        }
        width = max(2, width & ~1)
        height = max(2, height & ~1)
        return (width, height)
    }

    // MARK: 会话

    /// 建立（或重建）压缩会话
    private func makeSession(width: Int, height: Int, config: Config) -> Bool {
        invalidateSession()

        var specification: [String: Any] = [:]
        if #available(iOS 17.4, *) {
            specification[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String] = true
        }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        ]

        var newSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: { outputCallbackRefCon, sourceFrameRefCon, status, flags, sampleBuffer in
                guard let outputCallbackRefCon else { return }
                let encoder = Unmanaged<H264Encoder>.fromOpaque(outputCallbackRefCon).takeUnretainedValue()
                encoder.handleEncoded(status: status, flags: flags, sampleBuffer: sampleBuffer, sourceFrameRefCon: sourceFrameRefCon)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else {
            NSLog("[投屏] H.264 编码会话创建失败：%d", status)
            return false
        }

        session = newSession
        sessionWidth = width
        sessionHeight = height
        // 新会话的第一帧必须是 IDR
        keyFrameLock.lock()
        forceKeyFrame = true
        keyFrameLock.unlock()
        applyProperties(to: newSession, config: config, width: width)
        appliedConfig = config
        VTCompressionSessionPrepareToEncodeFrames(newSession)
        NSLog("[投屏] H.264 编码会话就绪：%d×%d，码率 %d kbps", width, height, targetBitrateKbps(quality: config.quality, width: width))
        return true
    }

    /// 释放当前会话
    ///
    /// - Parameter flush: 是否先把待编码的帧冲出来。销毁对象时不能冲，
    ///   否则回调可能在对象析构过程中被调用。
    private func invalidateSession(flush: Bool = true) {
        if let session {
            if flush {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            }
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        sessionWidth = 0
        sessionHeight = 0
        appliedConfig = nil
    }

    /// 设置会话属性
    ///
    /// 注意：iOS 18 / macOS 15 的公开头文件里没有 `kVTVideoEncoderSpecification_RealTime`
    /// 这一类常量（那套键名不存在，VideoToolbox 后来改成了会话属性），
    /// 所以建会话时只填规格字典，其余全部用下面的会话属性设置。
    /// 公开头文件只提供 `VTSessionSetProperty`（`VTCompressionSessionSetProperty`
    /// 这个新名字虽然已经导出在 dylib 里，但公开头文件没有声明，Swift 调不到）。
    private func applyProperties(to session: VTCompressionSession, config: Config, width: Int) {
        let fps = max(1, config.fps)
        // 实时模式：不缓冲、不重排，延迟优先
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        // 静止画面每 2 秒一个关键帧，新连接能很快出画
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: targetBitrateKbps(quality: config.quality, width: width) * 1000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
    }

    deinit {
        configLock.lock()
        invalidateSession(flush: false)
        configLock.unlock()
    }

    // MARK: 像素转换

    /// 把任意输入的像素缓冲缩放并转成 420f
    private func makeConvertedBuffer(from source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        guard let pool = makePixelPool(width: width, height: height) else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }

        var image = CIImage(cvPixelBuffer: source)
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }

        // 等比缩放（竖屏时按宽度限制，比例不变）
        let scale = min(1.0, Double(width) / extent.width)
        if scale < 1.0 {
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        // 裁到目标尺寸，顺带抹掉缩放后可能差一两个像素的误差
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        image = image.cropped(to: target)
        context.render(image, to: buffer, bounds: target, colorSpace: colorSpace)
        return buffer
    }

    /// 420f 像素缓冲池（复用缓冲，广播扩展的 50MB 内存上限下更稳）
    private func makePixelPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pixelPool, poolWidth == width, poolHeight == height {
            return pixelPool
        }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
            kCVPixelBufferPoolMinimumBufferCountKey as String: 3
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            return nil
        }
        pixelPool = pool
        poolWidth = width
        poolHeight = height
        return pool
    }

    // MARK: 编码输出

    /// VideoToolbox 的编码回调
    fileprivate func handleEncoded(
        status: OSStatus,
        flags: VTEncodeInfoFlags,
        sampleBuffer: CMSampleBuffer?,
        sourceFrameRefCon: UnsafeMutableRawPointer?
    ) {
        // 收回帧信息（encode() 里 retain 过）
        let context = sourceFrameRefCon.map { Unmanaged<FrameContext>.fromOpaque($0).takeRetainedValue() }

        guard status == noErr, let sampleBuffer else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let width = context?.width ?? 0
        let height = context?.height ?? 0

        // 参数集：变化了才往外报
        if let description = CMSampleBufferGetFormatDescription(sampleBuffer) {
            emitFormatIfNeeded(description, width: width, height: height)
        }

        guard let data = copySampleData(sampleBuffer) else { return }

        let encodeMs = context.map { (CFAbsoluteTimeGetCurrent() - $0.start) * 1000 } ?? 0
        let frame = EncodedVideoFrame(
            data: data,
            width: width,
            height: height,
            encodeMs: encodeMs,
            isKeyframe: isKeyFrame(sampleBuffer)
        )
        onFrame?(frame)
    }

    /// 参数集变化时回调（宽高或 SPS/PPS 变了都要重发）
    private func emitFormatIfNeeded(_ description: CMVideoFormatDescription, width: Int, height: Int) {
        guard let sps = parameterSet(description, index: 0),
              let pps = parameterSet(description, index: 1) else { return }

        formatLock.lock()
        let unchanged = lastFormat.map {
            $0.sps == sps && $0.pps == pps && $0.width == width && $0.height == height
        } ?? false
        formatLock.unlock()
        if unchanged { return }

        var format = VideoFormat()
        format.width = width
        format.height = height
        format.sps = sps
        format.pps = pps

        formatLock.lock()
        lastFormat = format
        formatLock.unlock()

        onFormat?(format)
    }

    /// 取 H.264 参数集（SPS=0 / PPS=1）
    private func parameterSet(_ description: CMVideoFormatDescription, index: Int) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        var count = 0
        var headerLength: UInt32 = 4
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description,
            parameterSetIndex: index,
            parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &headerLength
        )
        guard status == noErr, let pointer, size > 0 else { return nil }
        return Data(bytes: pointer, count: size)
    }

    /// 拷贝一个访问单元的字节（数据不一定连续，用 CMBlockBuffer 逐段拷）
    private func copySampleData(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard status == kCMBlockBufferNoErr else { return nil }
        return data
    }

    /// 是否关键帧
    private func isKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) else {
            return true
        }
        guard CFArrayGetCount(attachments) > 0,
              let raw = CFArrayGetValueAtIndex(attachments, 0) else { return true }
        let dictionary = unsafeBitCast(raw, to: CFDictionary.self)
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        guard let value = CFDictionaryGetValue(dictionary, key) else { return true }
        let notSync = unsafeBitCast(value, to: CFBoolean.self)
        return !CFBooleanGetValue(notSync)
    }
}

/// 单帧的附加信息，通过 sourceFrameRefcon 带回编码回调
private final class FrameContext {
    let width: Int
    let height: Int
    /// 本帧开始处理的时刻，用来算单帧耗时
    let start: CFTimeInterval

    init(width: Int, height: Int, start: CFTimeInterval) {
        self.width = width
        self.height = height
        self.start = start
    }
}
