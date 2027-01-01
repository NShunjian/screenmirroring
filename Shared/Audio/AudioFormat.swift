import Foundation
import AudioToolbox

// ============================================================================
//  线路协议里的音频格式
//
//  声音从 iPhone 传到电脑，走的是「原始 PCM」：
//    - 不压缩：延迟最低，扩展里也不用碰 AudioUnit（系统广播扩展禁用音频单元）
//    - 电脑端按时间戳排队播放，中间空档自动补静音
//
//  audioConfig 消息带的是「怎么读这段 PCM」的参数，
//  audio 消息带的是「这一段 PCM 的字节 + 它的时间戳」。
// ============================================================================

/// 一段 PCM 音频的参数
///
/// 字段刻意只保留重建 `AudioStreamBasicDescription` 必需的那些，
/// 这样线路协议短、Mac 端和 iPhone 端都不会因为格式细节对不上而解不出来。
struct AudioFormatInfo: Equatable {
    /// 采样率（Hz）
    var sampleRate: Double = 44100
    /// 声道数
    var channels: Int = 1
    /// 每个声道占多少位
    var bitsPerChannel: Int = 16
    /// 格式标志（kAudioFormatFlags）
    var flags: UInt32 = UInt32(kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)
    /// 一个数据包多少字节
    var bytesPerPacket: UInt32 = 2
    /// 一个包里多少帧
    var framesPerPacket: UInt32 = 1
    /// 一帧多少字节（一个采样点 × 全部声道）
    var bytesPerFrame: UInt32 = 2

    // MARK: - 与 ASBD 互转

    /// 从 ASBD 读出参数
    ///
    /// 只认线性 PCM —— ReplayKit 给的就是这个。
    static func from(asbd: AudioStreamBasicDescription) -> AudioFormatInfo? {
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0, asbd.mBitsPerChannel > 0 else { return nil }
        var info = AudioFormatInfo()
        info.sampleRate = asbd.mSampleRate
        info.channels = Int(asbd.mChannelsPerFrame)
        info.bitsPerChannel = Int(asbd.mBitsPerChannel)
        info.flags = asbd.mFormatFlags
        info.bytesPerPacket = asbd.mBytesPerPacket
        info.framesPerPacket = asbd.mFramesPerPacket
        info.bytesPerFrame = asbd.mBytesPerFrame
        return info
    }

    /// 重建 ASBD（给 AudioQueue 播放用）
    var asbd: AudioStreamBasicDescription {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = sampleRate
        asbd.mFormatID = kAudioFormatLinearPCM
        asbd.mFormatFlags = flags
        asbd.mBytesPerPacket = bytesPerPacket
        asbd.mFramesPerPacket = framesPerPacket
        asbd.mBytesPerFrame = bytesPerFrame
        asbd.mChannelsPerFrame = UInt32(channels)
        asbd.mBitsPerChannel = UInt32(bitsPerChannel)
        return asbd
    }

    // MARK: - 常用判断

    var isFloat: Bool { flags & UInt32(kAudioFormatFlagIsFloat) != 0 }
    var isSignedInteger: Bool { flags & UInt32(kAudioFormatFlagIsSignedInteger) != 0 }
    var isBigEndian: Bool { flags & UInt32(kAudioFormatFlagIsBigEndian) != 0 }
    var isNonInterleaved: Bool { flags & UInt32(kAudioFormatFlagIsNonInterleaved) != 0 }
    /// 是不是「可以直接按 16 位整数采样点处理」的常见格式
    var isPlain16Bit: Bool {
        bitsPerChannel == 16 && !isFloat && isSignedInteger && !isBigEndian
    }
    /// 每秒多少字节
    var bytesPerSecond: Int {
        Int(sampleRate) * Int(bytesPerFrame)
    }

    // MARK: - 线路编解码

    /// 编码成 audioConfig 的负载（28 字节，大端）
    func encode() -> Data {
        var out = Data()
        out.appendBigEndian(Float32(sampleRate).bitPattern)
        out.appendBigEndian(UInt32(channels))
        out.appendBigEndian(UInt32(bitsPerChannel))
        out.appendBigEndian(flags)
        out.appendBigEndian(bytesPerPacket)
        out.appendBigEndian(framesPerPacket)
        out.appendBigEndian(bytesPerFrame)
        return out
    }

    static func decode(_ data: Data) -> AudioFormatInfo? {
        var cursor = 0
        func nextUInt32() -> UInt32? {
            guard cursor + 4 <= data.count else { return nil }
            var value: UInt32 = 0
            for i in 0..<4 {
                value = (value << 8) | UInt32(data[data.startIndex + cursor + i])
            }
            cursor += 4
            return value
        }
        guard let rateBits = nextUInt32(),
              let channels = nextUInt32(),
              let bits = nextUInt32(),
              let flags = nextUInt32(),
              let bytesPerPacket = nextUInt32(),
              let framesPerPacket = nextUInt32(),
              let bytesPerFrame = nextUInt32(),
              channels > 0, bits > 0 else { return nil }

        var info = AudioFormatInfo()
        info.sampleRate = Double(Float32(bitPattern: rateBits))
        info.channels = Int(channels)
        info.bitsPerChannel = Int(bits)
        info.flags = flags
        info.bytesPerPacket = bytesPerPacket
        info.framesPerPacket = framesPerPacket
        info.bytesPerFrame = bytesPerFrame
        return info
    }
}

/// 一段音频：时间戳 + PCM 字节
///
/// 时间戳用来在电脑端排时间轴：App 声音在系统广播里是「一段一段」来的，
/// 中间可能空好几秒，电脑端按时间戳补静音，听起来才是连续的。
struct AudioChunk {
    /// 这一段在音频时间轴上的位置（秒）
    var pts: Double = 0
    /// 原始 PCM 字节
    var pcm: Data = Data()

    /// 编码成 audio 消息的负载：[8 字节时间戳][PCM 字节]
    func encode() -> Data {
        var out = Data()
        out.appendBigEndian64(pts.bitPattern)
        out.append(pcm)
        return out
    }

    static func decode(_ data: Data) -> AudioChunk? {
        guard data.count >= 8 else { return nil }
        var bits: UInt64 = 0
        for i in 0..<8 {
            bits = (bits << 8) | UInt64(data[data.startIndex + i])
        }
        var chunk = AudioChunk()
        chunk.pts = Double(bitPattern: bits)
        chunk.pcm = data.subdata(in: (data.startIndex + 8)..<data.endIndex)
        return chunk
    }
}

extension Data {
    /// 追加 8 字节大端整数（音频时间戳用双精度，所以是 64 位）
    mutating func appendBigEndian64(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}
