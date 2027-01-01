import Foundation
import CoreImage
import CoreVideo

/// 一帧编码结果
struct EncodedFrame {
    let jpeg: Data
    let width: Int
    let height: Int
    let encodeMs: Double
}

/// CVPixelBuffer → JPEG（带下采样与画质控制）
///
/// 使用 CoreImage 直接从像素缓冲生成 JPEG，避免 UIImage 中转造成的额外内存拷贝。
final class FrameEncoder {
    private let context: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init() {
        context = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: false])
    }

    func encode(pixelBuffer: CVPixelBuffer, maxWidth: Int, quality: Double) -> EncodedFrame? {
        let start = CFAbsoluteTimeGetCurrent()

        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }

        // 长边按需下采样（手机竖屏时 width < height，按宽度限制即可）
        if maxWidth > 0, extent.width > Double(maxWidth) {
            let scale = Double(maxWidth) / extent.width
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        // ImageIO 的质量键是 CFString，CoreImage 的选项是 NSString 枚举，需要显式转换
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality
        ]
        guard let jpeg = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options) else {
            return nil
        }

        let outExtent = image.extent
        return EncodedFrame(
            jpeg: jpeg,
            width: Int(outExtent.width.rounded()),
            height: Int(outExtent.height.rounded()),
            encodeMs: (CFAbsoluteTimeGetCurrent() - start) * 1000
        )
    }
}
