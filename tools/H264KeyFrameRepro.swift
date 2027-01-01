import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

// ============================================================================
//  绿屏复现工具
//
//  复现「连接成功后短暂绿屏」的成因：
//  H.264 的 P 帧依赖前面的参考帧。接收端刚建好解码器时手里没有任何参考帧，
//  如果这时候喂进去一个 P 帧，解码器会「解出来」——但解出来的是一片噪声
//  （在真机上表现为整屏绿色）。等下一个 IDR 到了，画面才恢复正常。
//
//  用法：
//    swiftc -O tools/H264KeyFrameRepro.swift tools/TestH264Encoder.swift \
//      MacReceiver/Server/H264Decoder.swift Shared/WireProtocol.swift -o /tmp/greenrepro
//    /tmp/greenrepro
//
//  输出：
//    - 打印每个用例解码结果的平均颜色（绿屏的话 G 会异常偏高）
//    - 把解码结果写成 PNG，方便肉眼确认
// ============================================================================

@main
struct H264KeyFrameRepro {

    static func main() {
        let width = 720
        let height = 1556
        let fps = 15
        let frameCount = 40

        // 1. 编码一段画面，取出第一帧（IDR）和后面若干帧（P 帧）
        var buffers: [CVPixelBuffer] = []
        for index in 0..<frameCount {
            guard let buffer = makePixelBuffer(from: makeTestImage(width: width, height: height, phase: Double(index) * 0.35)) else { continue }
            buffers.append(buffer)
        }
        let frames = TestEncoder.shared.encode(frames: buffers, width: width, height: height, bitrate: 2_000_000, fps: fps)
        guard let first = frames.first, !first.config.sps.isEmpty else {
            print("❌ 没有编出帧")
            exit(1)
        }
        let keyframes = frames.filter { isIDR($0.sample) }.count
        print("编出 \(frames.count) 帧，其中 IDR \(keyframes) 帧")
        print("参数集：SPS \(first.config.sps.count) 字节，PPS \(first.config.pps.count) 字节")

        let config = first.config

        // 2. 用例 A：解码器刚建好就先喂一个 P 帧（= 真机重连后的第一帧）
        if let firstP = frames.first(where: { !isIDR($0.sample) }) {
            let decoder = H264Decoder()
            _ = decoder.configure(config)
            let image = decoder.decode(sample: firstP.sample)
            report("A. 新解码器直接喂 P 帧", image, path: "/tmp/greenrepro-A-pframe.png")
        }

        // 3. 用例 B：先喂 IDR 再喂 P 帧（正常顺序）
        do {
            let decoder = H264Decoder()
            _ = decoder.configure(config)
            if let idr = frames.first(where: { isIDR($0.sample) }) {
                _ = decoder.decode(sample: idr.sample)
            }
            if let firstP = frames.first(where: { !isIDR($0.sample) }) {
                let image = decoder.decode(sample: firstP.sample)
                report("B. 先 IDR 再 P 帧", image, path: "/tmp/greenrepro-B-idr-first.png")
            }
        }

        // 4. 用例 C：模拟「连接后一直发 P 帧」的稳态（IDR 之前的那些帧）
        do {
            let decoder = H264Decoder()
            _ = decoder.configure(config)
            var count = 0
            for frame in frames where !isIDR(frame.sample) {
                let image = decoder.decode(sample: frame.sample)
                count += 1
                if count == 3 {
                    report("C. 新解码器连喂 3 个 P 帧", image, path: "/tmp/greenrepro-C-pframes.png")
                    break
                }
            }
        }

        // 5. 用例 D：先丢几个 P 帧，等 IDR 到了画面要立刻恢复
        do {
            let decoder = H264Decoder()
            _ = decoder.configure(config)
            for frame in frames where !isIDR(frame.sample) {
                _ = decoder.decode(sample: frame.sample)
            }
            if let idr = frames.first(where: { isIDR($0.sample) }) {
                let image = decoder.decode(sample: idr.sample)
                report("D. 丢掉前面所有 P 帧，IDR 到达后", image, path: "/tmp/greenrepro-D-recover.png")
            }
        }
    }

    // MARK: - 辅助

    /// 这个访问单元里有没有 IDR 帧
    ///
    /// 注意：VideoToolbox 吐出来的每一帧前面都带一个 SEI NAL，
    /// 所以不能只看第一个 NAL 的类型，必须整个访问单元都扫一遍。
    static func isIDR(_ data: Data) -> Bool {
        var offset = data.startIndex
        while offset + 4 <= data.endIndex {
            var length = 0
            for i in 0..<4 {
                length = (length << 8) | Int(data[offset + i])
            }
            offset += 4
            guard length > 0, offset + length <= data.endIndex else { break }
            if data[offset] & 0x1F == 5 { return true }
            offset += length
        }
        return false
    }

    private static func report(_ title: String, _ image: CGImage?, path: String) {
        guard let image else {
            print("\n【\(title)】解码失败（没有输出）")
            return
        }
        let (r, g, b) = averageColor(image)
        let rep = NSBitmapImageRep(cgImage: image)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        let green = g > r + 15 && g > b + 15
        print("\n【\(title)】")
        print("  尺寸：\(image.width)×\(image.height)")
        print(String(format: "  平均颜色：R %.0f  G %.0f  B %.0f", r, g, b))
        print(green ? "  ⚠️  偏绿 —— 这就是真机上的绿屏" : "  ✅ 颜色正常")
        print("  已保存：\(path)")
    }

    /// 取图片的平均颜色
    private static func averageColor(_ image: CGImage) -> (Double, Double, Double) {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (0, 0, 0) }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var r = 0.0, g = 0.0, b = 0.0
        let count = width * height
        for i in 0..<count {
            r += Double(pixels[i * 4])
            g += Double(pixels[i * 4 + 1])
            b += Double(pixels[i * 4 + 2])
        }
        return (r / Double(count), g / Double(count), b / Double(count))
    }
}
