import Foundation

// ============================================================================
//  PCM 格式转换（纯 Swift，不依赖任何 Apple 框架，Mac / iOS 都能编）
//
//  为什么要单独抽出来：ReplayKit 给的 App 音格式并不统一，
//  有大端/小端、交织/非交织、整数/浮点、1~2 声道等各种组合。
//  在手机端一次性统一成「16 位小端、单声道、交织」，
//  电脑端就只需要认一种格式，不用猜、也不会解出噪声。
//
//  这个文件刻意不 import AudioToolbox，这样可以用普通 swiftc
//  在 Mac 上编译成小工具，单独验证转换逻辑对不对。
// ============================================================================

/// PCM 数据转换
enum PCMCodec {

    /// 把任意支持的 PCM 转成 16 位小端单声道交织
    ///
    /// - Parameters:
    ///   - channelBuffers: 每个声道的字节。
    ///     交织时只有一个元素（所有声道交错在一起）；
    ///     非交织时每个声道一个元素。
    ///   - channels: ASBD 里声明的声道数
    ///   - bitsPerSample: 每个采样点多少位（16 或 32）
    ///   - isFloat: 是不是浮点采样
    ///   - declaredBigEndian: ASBD 里声明的字节序
    ///   - nonInterleaved: 是不是非交织
    /// - Returns: 16 位小端单声道 PCM；格式不支持时返回空
    static func toMono16LE(
        channelBuffers: [[UInt8]],
        channels: Int,
        bitsPerSample: Int,
        isFloat: Bool,
        declaredBigEndian: Bool,
        nonInterleaved: Bool
    ) -> Data {
        // 只支持 16 位整数和 32 位浮点/整数，其余格式放弃
        guard bitsPerSample == 16 || bitsPerSample == 32 else { return Data() }
        guard channels > 0 else { return Data() }

        var perChannel: [[UInt8]]
        if nonInterleaved {
            perChannel = channelBuffers
        } else if channelBuffers.count == 1 {
            // 交织：一个缓冲区里按声道交错，拆成每声道一条
            let bytes = channelBuffers[0]
            let frameSize = channels * bitsPerSample / 8
            guard frameSize > 0, bytes.count >= frameSize else { return Data() }
            let frames = bytes.count / frameSize
            perChannel = (0..<channels).map { ch in
                var plane = [UInt8](repeating: 0, count: frames * (bitsPerSample / 8))
                for frame in 0..<frames {
                    let src = frame * frameSize + ch * (bitsPerSample / 8)
                    let dst = frame * (bitsPerSample / 8)
                    for b in 0..<(bitsPerSample / 8) {
                        plane[dst + b] = bytes[src + b]
                    }
                }
                return plane
            }
        } else {
            // 少见：声明为交织却给了多个缓冲区，按每个缓冲区一个声道处理
            perChannel = channelBuffers
        }

        // 各声道长度取最短，避免越界
        let frameCount = perChannel.map { $0.count / (bitsPerSample / 8) }.min() ?? 0
        guard frameCount > 0 else { return Data() }

        // 字节序：ASBD 说了就照做；没说的话，用「哪种解释更像真实波形」来判断。
        //
        // 为什么要猜：ReplayKit 的 App 音在不同系统版本上字节序并不一致
        // （有资料写的是大端，但标志位未必可靠）。按错的字节序读会得到满屏噪声，
        // 而真实音频的采样值分布明显集中在 0 附近，所以可以用平均幅度来判别。
        var bigEndian = declaredBigEndian
        if !declaredBigEndian && bitsPerSample == 16 && !perChannel.isEmpty {
            let direct = meanMagnitude(perChannel[0], bitsPerSample: bitsPerSample, bigEndian: false)
            let swapped = meanMagnitude(perChannel[0], bitsPerSample: bitsPerSample, bigEndian: true)
            // 直接读出来全是巨大的数值、交换字节序后才像真实波形 → 用大端
            if direct > 12000 && swapped < 3000 {
                bigEndian = true
            }
        }

        var out = Data(count: frameCount * 2)
        out.withUnsafeMutableBytes { rawOut in
            guard let dst = rawOut.bindMemory(to: Int16.self).baseAddress else { return }
            for frame in 0..<frameCount {
                var sum = 0.0
                for channel in 0..<perChannel.count {
                    let value = sampleValue(
                        perChannel[channel],
                        offset: frame * (bitsPerSample / 8),
                        bitsPerSample: bitsPerSample,
                        isFloat: isFloat,
                        bigEndian: bigEndian
                    )
                    sum += value
                }
                let average = sum / Double(perChannel.count)
                let clamped = max(-32768.0, min(32767.0, average))
                dst[frame] = Int16(clamped)
            }
        }
        return out
    }

    /// 读一个采样点，转成 -32768~32767 的范围
    private static func sampleValue(
        _ bytes: [UInt8],
        offset: Int,
        bitsPerSample: Int,
        isFloat: Bool,
        bigEndian: Bool
    ) -> Double {
        let bytesPerSample = bitsPerSample / 8
        guard offset + bytesPerSample <= bytes.count else { return 0 }

        if bytesPerSample == 2 {
            let b0 = bytes[offset], b1 = bytes[offset + 1]
            let raw: UInt16 = bigEndian
                ? (UInt16(b0) << 8 | UInt16(b1))
                : (UInt16(b1) << 8 | UInt16(b0))
            return Double(Int16(bitPattern: raw))
        }

        // 32 位
        let b0 = bytes[offset], b1 = bytes[offset + 1], b2 = bytes[offset + 2], b3 = bytes[offset + 3]
        let raw: UInt32 = bigEndian
            ? (UInt32(b0) << 24 | UInt32(b1) << 16 | UInt32(b2) << 8 | UInt32(b3))
            : (UInt32(b3) << 24 | UInt32(b2) << 16 | UInt32(b1) << 8 | UInt32(b0))
        if isFloat {
            let value = Double(Float(bitPattern: raw))
            return max(-1.0, min(1.0, value)) * 32767.0
        }
        // 32 位整数：取高 16 位
        return Double(Int32(bitPattern: raw) >> 16)
    }

    /// 一段数据的平均绝对幅度（用来判断字节序）
    private static func meanMagnitude(_ bytes: [UInt8], bitsPerSample: Int, bigEndian: Bool) -> Double {
        let bytesPerSample = bitsPerSample / 8
        let frames = bytes.count / bytesPerSample
        guard frames > 0 else { return 0 }
        var total = 0.0
        for frame in 0..<frames {
            let offset = frame * bytesPerSample
            if bytesPerSample == 2 {
                let b0 = bytes[offset], b1 = bytes[offset + 1]
                let raw: UInt16 = bigEndian
                    ? (UInt16(b0) << 8 | UInt16(b1))
                    : (UInt16(b1) << 8 | UInt16(b0))
                total += Double(abs(Int16(bitPattern: raw)))
            } else {
                total += 1000
            }
        }
        return total / Double(frames)
    }
}
