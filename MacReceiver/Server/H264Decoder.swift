import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// H.264 硬解码器：把 iPhone 传来的 H.264 码流还原成图片
///
/// iPhone 端用 VideoToolbox 硬件编码，输出是 AVCC 格式（4 字节长度前缀的 NAL 序列）。
/// 解码必须先拿到 SPS/PPS 才能构造 `CMVideoFormatDescription`，参数集或分辨率一变就要重建解码器。
///
/// 线程模型：所有方法都在调用方的串行队列上执行（StreamServer 的后台队列），内部不加锁。
final class H264Decoder {
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var lastConfig: VideoConfigPayload?
    private var ciContext: CIContext?
    /// 还在等关键帧
    ///
    /// 每次新建解码器都要重新置位：解码器手里没有任何参考帧，
    /// 这时候喂 P 帧会解出一片绿噪声，必须先等到 IDR。
    private var awaitingKeyFrame = true

    /// 当前是不是在等关键帧（等的时候收到的帧会被直接丢掉，不是解码失败）
    var isWaitingForKeyFrame: Bool { awaitingKeyFrame }

    /// 收到新的参数集：重建解码器。参数没变则直接复用。
    @discardableResult
    func configure(_ config: VideoConfigPayload) -> Bool {
        guard !config.sps.isEmpty, !config.pps.isEmpty else {
            NSLog("[投屏] H.264 参数集为空，忽略")
            return false
        }
        if lastConfig == config, session != nil { return true }

        invalidate()

        var description: CMVideoFormatDescription?
        let formatStatus = Self.makeFormatDescription(sps: config.sps, pps: config.pps, out: &description)
        guard formatStatus == noErr, let description else {
            NSLog("[投屏] H.264 参数集解析失败：%d", formatStatus)
            return false
        }
        formatDescription = description

        // 先试硬件解码，失败再退回软件解码（老机器或异常码流时更稳）
        let hardware: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
        ]
        var newSession: VTDecompressionSession?
        var status = Self.makeSession(
            description: description,
            specification: hardware as CFDictionary,
            out: &newSession
        )
        if status != noErr || newSession == nil {
            status = Self.makeSession(description: description, specification: nil, out: &newSession)
            guard status == noErr, newSession != nil else {
                NSLog("[投屏] H.264 解码器创建失败：%d", status)
                return false
            }
            NSLog("[投屏] H.264 已退回软件解码")
        }

        session = newSession
        lastConfig = config
        // 新建的解码器没有参考帧，必须先等到 IDR
        awaitingKeyFrame = true
        if ciContext == nil { ciContext = CIContext(options: nil) }
        NSLog("[投屏] H.264 解码器就绪：%d×%d", config.width, config.height)
        return true
    }

    /// 解码一帧 AVCC 访问单元，失败返回 nil
    func decode(sample: Data) -> CGImage? {
        guard let session, let formatDescription, !sample.isEmpty else { return nil }

        // 关键帧闸门：解码器刚建好时手里没有参考帧，
        // 这时候喂进去的 P 帧会「解出来」，但解出来的是一片绿噪声。
        // 所以在收到 IDR 之前一律不显示。
        if awaitingKeyFrame {
            switch Self.containsKeyFrame(sample) {
            case .keyFrame:
                awaitingKeyFrame = false
            case .noKeyFrame:
                return nil
            case .unparsable:
                // 码流格式不认识，只能照常试试看
                awaitingKeyFrame = false
            }
        }

        // 注意：这里必须让块缓冲区自己持有一份拷贝。
        // 如果把 Data 的内存指针直接交给 CMBlockBufferCreateWithMemoryBlock，
        // 块缓冲区会接管这块内存的所有权，等 VideoToolbox 释放采样缓冲时就把
        // Data 的存储释放掉，Data 随后再释放一次 → 双重释放崩溃。
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: sample.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: sample.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let blockBuffer else {
            NSLog("[投屏] H.264 数据块创建失败：%d", blockStatus)
            return nil
        }
        let copyStatus = sample.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: raw.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            NSLog("[投屏] H.264 数据拷贝失败：%d", copyStatus)
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 600),
            presentationTimeStamp: CMTime(value: 1, timescale: 600),
            decodeTimeStamp: .invalid
        )
        var sampleSize = sample.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            NSLog("[投屏] H.264 采样缓冲创建失败：%d", sampleStatus)
            return nil
        }

        // 不启用异步解码：解码完成后才返回，保证画面顺序与到达顺序一致
        var output: CGImage?
        var infoFlags = VTDecodeInfoFlags()
        var handlerStatus: OSStatus = noErr
        var handlerGotImage = false
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, imageBuffer, _, _ in
            handlerStatus = status
            handlerGotImage = imageBuffer != nil
            guard status == noErr, let imageBuffer else { return }
            output = self.makeImage(from: imageBuffer)
        }
        guard decodeStatus == noErr else {
            NSLog("[投屏] H.264 解码调用失败：%d（%d 字节）", decodeStatus, sample.count)
            return nil
        }
        guard let output else {
            // 回调里的失败之前是静默的，这里必须打出来，否则「一帧都解不出来」完全没线索
            NSLog("[投屏] H.264 帧解码无输出：回调状态 %d，是否有图像 %@，infoFlags %d，%d 字节",
                  handlerStatus, handlerGotImage ? "有" : "无", infoFlags.rawValue, sample.count)
            return nil
        }
        return output
    }

    /// 释放解码器（参数集变化或连接结束时调用）
    func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        lastConfig = nil
        awaitingKeyFrame = true
    }

    // MARK: - 内部

    /// 这个访问单元里有没有关键帧（IDR）
    enum KeyFrameScan {
        /// 有关键帧
        case keyFrame
        /// 没有关键帧（纯 P 帧）
        case noKeyFrame
        /// 码流格式不认识，解析不出来
        case unparsable
    }

    /// 扫一遍 AVCC 访问单元，看里面有没有 IDR
    ///
    /// AVCC 的格式是「4 字节大端长度 + NAL」，NAL 头的低 5 位是类型：
    /// 1 = 非 IDR 分片，5 = IDR，6 = SEI，7 = SPS，8 = PPS。
    ///
    /// 注意：VideoToolbox 吐出来的**每一帧**前面都会带一个 SEI NAL，
    /// 所以不能只看第一个 NAL 的类型，必须整个访问单元都扫一遍。
    static func containsKeyFrame(_ sample: Data) -> KeyFrameScan {
        var offset = sample.startIndex
        var sawAnyNAL = false
        while offset + 4 <= sample.endIndex {
            var length = 0
            for i in 0..<4 {
                length = (length << 8) | Int(sample[offset + i])
            }
            offset += 4
            guard length > 0, offset + length <= sample.endIndex else {
                return sawAnyNAL ? .noKeyFrame : .unparsable
            }
            sawAnyNAL = true
            if sample[offset] & 0x1F == 5 { return .keyFrame }
            offset += length
        }
        return sawAnyNAL ? .noKeyFrame : .unparsable
    }

    private static func makeFormatDescription(
        sps: Data,
        pps: Data,
        out: UnsafeMutablePointer<CMVideoFormatDescription?>
    ) -> OSStatus {
        var status: OSStatus = noErr
        sps.withUnsafeBytes { spsRaw in
            guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress else { return }
            pps.withUnsafeBytes { ppsRaw in
                guard let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                var pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                var sizes: [Int] = [spsRaw.count, ppsRaw.count]
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,   // AVCC：NAL 长度前缀 4 字节
                    formatDescriptionOut: out
                )
            }
        }
        return status
    }

    private static func makeSession(
        description: CMVideoFormatDescription,
        specification: CFDictionary?,
        out: UnsafeMutablePointer<VTDecompressionSession?>
    ) -> OSStatus {
        VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: specification,
            imageBufferAttributes: nil,
            outputCallback: nil,   // 用 DecodeFrameWithOutputHandler，不走传统回调
            decompressionSessionOut: out
        )
    }

    private func makeImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let context: CIContext
        if let ciContext {
            context = ciContext
        } else {
            context = CIContext(options: nil)
            ciContext = context
        }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard !image.extent.isEmpty else { return nil }
        return context.createCGImage(image, from: image.extent)
    }
}
