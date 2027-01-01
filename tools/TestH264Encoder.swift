import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// ============================================================================
//  测试用的 H.264 编码器 + 测试图像
//
//  编码参数与 iPhone 端一致（VideoToolbox 硬编 + 实时模式 + 禁止帧重排），
//  用来在没有真机的情况下验证整条链路：
//    - tools/H264RoundTrip.swift：本机编解码往返 + 像素比对
//    - tools/FakePhoneH264.swift：模拟一台 iPhone 走 TCP 把 H.264 推给 Mac
// ============================================================================

/// 生成一张带渐变和移动方块的测试图
func makeTestImage(width: Int, height: Int, phase: Double) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
    ) else {
        fatalError("无法创建绘图上下文")
    }

    ctx.setFillColor(CGColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let gradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(red: 0.95, green: 0.35, blue: 0.25, alpha: 1),
            CGColor(red: 0.20, green: 0.70, blue: 0.95, alpha: 1)
        ] as CFArray,
        locations: [0, 1]
    )
    if let gradient {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: Double(width), y: Double(height)),
            options: []
        )
    }

    // 几个色块，用来验证颜色还原
    let blocks: [(CGRect, CGColor)] = [
        (CGRect(x: Double(width) * 0.08, y: Double(height) * 0.80, width: Double(width) * 0.18, height: Double(height) * 0.10),
         CGColor(red: 1, green: 1, blue: 1, alpha: 1)),
        (CGRect(x: Double(width) * 0.62, y: Double(height) * 0.12, width: Double(width) * 0.20, height: Double(height) * 0.12),
         CGColor(red: 0, green: 0, blue: 0, alpha: 1)),
        (CGRect(x: Double(width) * 0.30, y: Double(height) * 0.44, width: Double(width) * 0.40, height: Double(height) * 0.06),
         CGColor(red: 0.95, green: 0.85, blue: 0.15, alpha: 1))
    ]
    for (rect, color) in blocks {
        ctx.setFillColor(color)
        ctx.fill(rect)
    }

    // 随帧变化的移动方块，模拟真实运动画面
    let x = (0.5 + 0.35 * sin(phase)) * Double(width) - 40
    ctx.setFillColor(CGColor(red: 0.15, green: 0.95, blue: 0.55, alpha: 1))
    ctx.fill(CGRect(x: x, y: Double(height) * 0.5 - 40, width: 80, height: 80))

    guard let image = ctx.makeImage() else { fatalError("无法生成测试图") }
    return image
}

/// CGImage → BGRA 像素缓冲
func makePixelBuffer(from image: CGImage) -> CVPixelBuffer? {
    let width = image.width
    let height = image.height
    var pixelBuffer: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferCGImageCompatibilityKey: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey: true
    ]
    guard CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &pixelBuffer
    ) == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return buffer
}

/// 测试用 H.264 编码器
///
/// 注意：iOS 18 / macOS 15 的 SDK 里 `kVTVideoEncoderSpecification_*` 系列属性键
/// 已被 `kVTCompressionPropertyKey_*` 取代，必须在建会话后用 `VTSessionSetProperty` 设置。
final class TestEncoder {
    struct Output {
        let config: VideoConfigPayload
        let sample: Data
        let isKeyframe: Bool
    }

    static let shared = TestEncoder()

    private var session: VTCompressionSession?
    private var outputs: [Output] = []
    /// 编码输出是异步回调的，单帧编码时用条件变量等它出来
    private let outputCondition = NSCondition()
    private var pendingSPS: Data?
    private var pendingPPS: Data?
    private var dimensions = CGSize.zero

    func encode(frames: [CVPixelBuffer], width: Int, height: Int, bitrate: Int, fps: Int) -> [Output] {
        outputs = []
        pendingSPS = nil
        pendingPPS = nil
        dimensions = CGSize(width: width, height: height)

        guard beginSession(width: width, height: height, bitrate: bitrate, fps: fps) else {
            return []
        }
        for frame in frames {
            _ = encodeFrame(frame)
        }
        VTCompressionSessionCompleteFrames(session!, untilPresentationTimeStamp: .invalid)
        return outputs
    }

    /// 建立编码会话（可以一直复用，逐帧编码）
    @discardableResult
    func beginSession(width: Int, height: Int, bitrate: Int, fps: Int) -> Bool {
        outputs = []
        pendingSPS = nil
        pendingPPS = nil
        dimensions = CGSize(width: width, height: height)

        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { _, _, status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer else { return }
                TestEncoder.shared.consume(sampleBuffer)
            },
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            fatalError("编码器创建失败：\(status)")
        }

        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate) as CFTypeRef),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 2) as CFTypeRef),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        ]
        for (key, value) in properties {
            let propertyStatus = VTSessionSetProperty(session, key: key, value: value)
            if propertyStatus != noErr {
                print("⚠️  设置编码属性 \(key) 失败：\(propertyStatus)")
            }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return true
    }

    /// 编码一帧（会话已建立），返回这一帧的码流
    func encodeFrame(_ frame: CVPixelBuffer) -> Output? {
        guard let session else { return nil }
        outputCondition.lock()
        let startIndex = outputs.count
        outputCondition.unlock()

        let fps = 15
        let pts = CMTime(value: CMTimeValue(startIndex), timescale: CMTimeScale(fps))
        let frameProperties: CFDictionary? = startIndex == 0
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary)
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: frame,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
        if status != noErr { print("⚠️ 编码调用返回 \(status)") }

        // 等编码回调把这一帧吐出来。
        // 注意：硬件编码器第一帧有预热，输出可能延后好几秒，
        // 所以这里给足 5 秒（只影响这个测试工具，iPhone 端是连续编码，不受影响）。
        outputCondition.lock()
        var waited = 0.0
        while outputs.count == startIndex, waited < 5.0 {
            outputCondition.wait(until: Date().addingTimeInterval(0.05))
            waited += 0.05
        }
        let result = outputs.count > startIndex ? outputs[outputs.count - 1] : nil
        outputCondition.unlock()
        return result
    }

    func consume(_ sampleBuffer: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        guard let data = Self.copyData(sampleBuffer) else { return }

        var sps = Data()
        var pps = Data()
        var count: Int = 0
        var headerLength: Int32 = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &headerLength)
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
            parameterSetSizeOut: &spsSize, parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil)
        if let spsPtr { sps = Data(bytes: spsPtr, count: spsSize) }

        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
            parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil)
        if let ppsPtr { pps = Data(bytes: ppsPtr, count: ppsSize) }

        outputCondition.lock()
        if pendingSPS == nil { pendingSPS = sps }
        if pendingPPS == nil { pendingPPS = pps }

        let isKeyframe = data.count > 4 && (data[data.startIndex + 3] & 0x1F) == 5

        var config = VideoConfigPayload()
        config.width = Int(dimensions.width)
        config.height = Int(dimensions.height)
        config.sps = pendingSPS ?? Data()
        config.pps = pendingPPS ?? Data()

        outputs.append(Output(config: config, sample: data, isKeyframe: isKeyframe))
        outputCondition.signal()
        outputCondition.unlock()
    }

    private static func copyData(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        return status == kCMBlockBufferNoErr ? data : nil
    }
}
