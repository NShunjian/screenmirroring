import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// ============================================================================
//  诊断工具：打印 VideoToolbox 编码出来的每一帧里都有哪些 NAL
//
//  NAL 类型：1 = 非 IDR 分片，5 = IDR，6 = SEI，7 = SPS，8 = PPS
//
//  用法：
//    swiftc -O tools/H264NalDump.swift tools/TestH264Encoder.swift -o /tmp/naldump && /tmp/naldump
// ============================================================================

@main
struct H264NalDump {
    static func main() {
        let width = 720
        let height = 1556
        let fps = 15
        var buffers: [CVPixelBuffer] = []
        for index in 0..<12 {
            guard let buffer = makePixelBuffer(from: makeTestImage(width: width, height: height, phase: Double(index) * 0.35)) else { continue }
            buffers.append(buffer)
        }
        let frames = TestEncoder.shared.encode(frames: buffers, width: width, height: height, bitrate: 2_000_000, fps: fps)
        print("共 \(frames.count) 帧")
        for (index, frame) in frames.enumerated() {
            let nals = nalTypes(frame.sample)
            let names = nals.map { name($0) }.joined(separator: ",")
            print(String(format: "  第 %2d 帧  %6d 字节  标记为关键帧=%@  NAL: [%@]", index, frame.sample.count, frame.isKeyframe ? "是" : "否", names))
        }
    }

    /// 解析 AVCC：4 字节长度前缀 + NAL
    static func nalTypes(_ data: Data) -> [UInt8] {
        var types: [UInt8] = []
        var offset = data.startIndex
        while offset + 4 <= data.endIndex {
            var length = 0
            for i in 0..<4 {
                length = (length << 8) | Int(data[offset + i])
            }
            offset += 4
            guard length > 0, offset + length <= data.endIndex else { break }
            types.append(data[offset] & 0x1F)
            offset += length
        }
        return types
    }

    static func name(_ type: UInt8) -> String {
        switch type {
        case 1: return "非IDR"
        case 5: return "IDR"
        case 6: return "SEI"
        case 7: return "SPS"
        case 8: return "PPS"
        default: return "类型\(type)"
        }
    }
}
