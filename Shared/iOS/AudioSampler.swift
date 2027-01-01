import Foundation
import CoreMedia
import AudioToolbox

// ============================================================================
//  从 ReplayKit 的音频采样缓冲里取出 PCM
//
//  重要约束：系统广播扩展里**不允许用音频单元**（AudioUnit / AVAudioEngine），
//  正路就是直接处理原始采样缓冲。所以这里只做纯数据的转换。
//
//  这里把各种格式统一成一种：**16 位小端、单声道、交织 PCM**。
//  统一格式有两个好处：
//    1. ReplayKit 给的 App 音在不同系统版本上可能是大端、可能是非交织、
//       可能是浮点、声道数也可能变。在这里一次性转好，
//       电脑端就只需要认一种格式，不用猜。
//    2. 双声道下混成单声道，带宽减半，延迟也更低。
//
//  不做重采样：重采样要用 AudioConverter，扩展里有被系统限制的风险，
//  采样率不一致留给电脑端处理（AudioQueue 会自己转）。
// ============================================================================

enum AudioSampler {

    /// 取出来的一段音频
    struct Sample {
        /// 这段音频的参数
        var format: AudioFormatInfo
        /// PCM 字节
        var pcm: Data
        /// 在音频时间轴上的位置（秒）
        var pts: Double
    }

    /// 从采样缓冲里取音频，取不到或格式不认识就返回 nil
    static func sample(from sampleBuffer: CMSampleBuffer) -> Sample? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        // iOS 上这个函数直接返回指向 ASBD 的只读指针
        guard let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return nil }
        let asbd = asbdPointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        guard asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else { return nil }

        let channels = Int(asbd.mChannelsPerFrame)
        let bits = Int(asbd.mBitsPerChannel)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let declaredBigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0

        // 交织时一个缓冲区装所有声道；非交织时每个声道一个缓冲区
        guard let channelBuffers = copyAudioBuffers(from: sampleBuffer) else { return nil }
        guard !channelBuffers.isEmpty else { return nil }

        let pcm = PCMCodec.toMono16LE(
            channelBuffers: channelBuffers,
            channels: channels,
            bitsPerSample: bits,
            isFloat: isFloat,
            declaredBigEndian: declaredBigEndian,
            nonInterleaved: nonInterleaved
        )
        guard !pcm.isEmpty else { return nil }

        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let finalPTS = pts.isFinite ? pts : 0

        // 统一成 16 位小端单声道交织
        var info = AudioFormatInfo()
        info.sampleRate = asbd.mSampleRate
        info.channels = 1
        info.bitsPerChannel = 16
        info.flags = UInt32(kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)
        info.bytesPerFrame = 2
        info.bytesPerPacket = 2
        info.framesPerPacket = 1

        return Sample(format: info, pcm: pcm, pts: finalPTS)
    }

    // MARK: - 内部

    /// 把采样缓冲里的音频按声道拆开
    ///
    /// 返回的数组每个元素是一个声道的字节：
    ///   - 交织：一个元素（所有声道交错在一起）
    ///   - 非交织：每个声道一个元素
    private static func copyAudioBuffers(from sampleBuffer: CMSampleBuffer) -> [[UInt8]]? {
        // 先问需要多大的 AudioBufferList
        var sizeNeeded = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, sizeNeeded > 0 else { return nil }

        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: sizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: raw.assumingMemoryBound(to: AudioBufferList.self),
            bufferListSize: sizeNeeded,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        var out: [[UInt8]] = []
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            // 这里拿到的是新版 `AudioBuffer`（字节数字段叫 mDataByteSize，
            // 老式 `AudioBufferList` 里那一项才叫 mAudioDataByteSize）
            guard let data = buffer.mData, buffer.mDataByteSize > 0 else {
                out.append([])
                continue
            }
            let typed = UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self)
            out.append(Array(UnsafeBufferPointer(start: typed, count: Int(buffer.mDataByteSize))))
        }
        return out
    }

}
