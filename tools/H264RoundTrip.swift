import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// ============================================================================
//  H.264 编解码往返自测
//
//  在本机（Mac）上用 VideoToolbox 真实编码一段 H.264，再喂给 MacReceiver 的
//  H264Decoder 解码，逐帧比对像素。
//
//  作用：
//  1. 验证 H264Decoder 的 SPS/PPS 解析、AVCC 解析、硬解码、像素转换整条链路；
//  2. 验证线上格式（参数集 + AVCC 访问单元）与 iPhone 端将要发送的完全一致；
//  3. 无线也能回归 Mac 端解码逻辑。
//
//  用法：./scripts/h264-roundtrip.sh [输出目录]
// ============================================================================

// MARK: - 像素比对

func pixelData(_ image: CGImage) -> (pixels: [UInt8], width: Int, height: Int) {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else { return ([], 0, 0) }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return (pixels, width, height)
}

/// 平均绝对误差（0~255）
/// H.264 要求宽高为偶数，编码后可能比原图少 1 像素，这里按重叠区域比较。
func meanAbsoluteError(_ a: CGImage, _ b: CGImage) -> Double {
    let pa = pixelData(a)
    let pb = pixelData(b)
    guard pa.width > 0, pb.width > 0, pa.height > 0, pb.height > 0 else { return 255 }
    let width = min(pa.width, pb.width)
    let height = min(pa.height, pb.height)
    var total = 0.0
    var count = 0
    let step = 4 * max(1, min(width, height) / 120)   // 抽样比较，省时间
    var index = 0
    while index + 3 < pa.pixels.count {
        // 逐行比较重叠区域
        let row = index / (pa.width * 4)
        let column = index % (pa.width * 4)
        if row < height && column < width * 4 {
            let otherRow = row * pb.width * 4 + column
            if otherRow + 3 < pb.pixels.count {
                for channel in 0..<3 {
                    total += abs(Double(pa.pixels[index + channel]) - Double(pb.pixels[otherRow + channel]))
                }
                count += 3
            }
        }
        index += step
    }
    return count > 0 ? total / Double(count) : 255
}

func writePNG(_ image: CGImage, to path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

// MARK: - 主流程

@main
struct H264RoundTrip {
    static func main() {
    let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp"

    let width = 720
    let height = 1557
    let frameCount = 12
    let fps = 15

    print("=== H.264 往返自测 ===")
    print("分辨率：\(width)×\(height)，帧数：\(frameCount)，目标帧率：\(fps)")

    var sources: [CGImage] = []
    var buffers: [CVPixelBuffer] = []
    for index in 0..<frameCount {
        let image = makeTestImage(width: width, height: height, phase: Double(index) * 0.5)
        sources.append(image)
        guard let buffer = makePixelBuffer(from: image) else {
            fatalError("无法创建像素缓冲")
        }
        buffers.append(buffer)
    }

    let outputs = TestEncoder.shared.encode(
        frames: buffers, width: width, height: height, bitrate: 2_000_000, fps: fps)
    print("编码输出帧数：\(outputs.count)")

    guard let first = outputs.first else {
        print("❌ 编码器没有任何输出")
        exit(1)
    }
    print("参数集：SPS \(first.config.sps.count) 字节，PPS \(first.config.pps.count) 字节")
    let totalBytes = outputs.reduce(0) { $0 + $1.sample.count }
    print("码流总大小：\(totalBytes) 字节，平均每帧 \(totalBytes / max(1, outputs.count)) 字节")

    // 线上格式往返：参数集按协议编码 → 协议解码
    let wireConfig = Wire.encode(.videoConfig, first.config.encode())
    let decodedConfig = wireConfig.dropFirst(5)
    guard let parsed = VideoConfigPayload.decode(Data(decodedConfig)) else {
        print("❌ 线路协议参数集解析失败")
        exit(1)
    }
    print("协议往返参数集一致：\(parsed == first.config)")

    // 解码
    let decoder = H264Decoder()
    guard decoder.configure(parsed) else {
        print("❌ 解码器初始化失败")
        exit(1)
    }

    var decodedCount = 0
    var worstError = 0.0
    var lastImage: CGImage?
    for (index, output) in outputs.enumerated() {
        guard let image = decoder.decode(sample: output.sample) else {
            print("❌ 第 \(index) 帧解码失败")
            continue
        }
        decodedCount += 1
        lastImage = image
        if index < sources.count {
            let error = meanAbsoluteError(sources[index], image)
            worstError = max(worstError, error)
            print(String(format: "第 %2d 帧解码成功（%dx%d），平均误差 %.2f", index, image.width, image.height, error))
        }
    }

    if let lastImage {
        writePNG(lastImage, to: "\(outputDir)/h264-roundtrip-decoded.png")
        writePNG(sources[0], to: "\(outputDir)/h264-roundtrip-source.png")
        print("已保存对比图到 \(outputDir)/h264-roundtrip-*.png")
    }

    print("---")
    print("解码成功：\(decodedCount)/\(outputs.count)")
    print(String(format: "最大平均误差：%.2f", worstError))
    if decodedCount == outputs.count && worstError < 12 {
        print("✅ H.264 编解码往返自测通过")
        exit(0)
    } else {
        print("❌ 自测未达标")
        exit(1)
    }
    }
}
