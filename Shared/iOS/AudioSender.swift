import Foundation
import CoreMedia

// ============================================================================
//  音频发送器
//
//  把 ReplayKit 给的音频采样转成线路协议消息发出去：
//    - 格式变了 → 先发一条 audioConfig（电脑端重建 AudioQueue 输入格式）
//    - 每一段 → 发一条 audio（时间戳 + PCM 字节）
//
//  采样缓冲在回调返回之后就不能再用了，所以必须**同步**把 PCM 拷出来；
//  真正的网络发送由 StreamClient 在自己的队列上做，不会拖慢采集回调。
// ============================================================================

final class AudioSender {
    /// 取当前的上传连接（连接可能还没建好，或者中途换了）
    private let clientProvider: () -> StreamClient?
    /// 上一次发过的格式（变了才重发参数集）
    private var lastFormat: AudioFormatInfo?
    /// 是不是该发参数集了
    ///
    /// 重连之后电脑端换了一个新的客户端，它没收到过参数集，
    /// 所以必须把「待发参数集」重新置位——而且这个标记是在发送那一刻
    /// 和音频内容一起判断的，不会出现「音频先到、参数集后到」的乱序。
    private var needConfig = true
    private let lock = NSLock()

    /// 统计：收到多少段音频、多少字节（写日志用）
    private var chunkCount = 0
    private var byteCount = 0

    init(clientProvider: @escaping () -> StreamClient?) {
        self.clientProvider = clientProvider
    }

    /// 收一段音频采样，转成协议消息发出去
    ///
    /// 可以在任意线程调用。
    func send(sampleBuffer: CMSampleBuffer) {
        // 采样缓冲在回调返回后就失效了，必须当场把数据拷出来
        guard let sample = AudioSampler.sample(from: sampleBuffer) else { return }

        lock.lock()
        // 格式变了、或者刚换了连接 → 这一段之前要先发参数集
        let formatChanged = needConfig || lastFormat != sample.format
        if formatChanged {
            needConfig = false
            lastFormat = sample.format
        }
        chunkCount += 1
        byteCount += sample.pcm.count
        let count = chunkCount
        let bytes = byteCount
        lock.unlock()

        guard let client = clientProvider() else { return }

        // 参数集必须排在音频前面，电脑端要靠它才知道怎么读这段 PCM
        if formatChanged {
            client.sendAudioConfig(sample.format)
        }

        var chunk = AudioChunk()
        chunk.pts = sample.pts
        chunk.pcm = sample.pcm
        client.sendAudioChunk(chunk)

        if count == 1 || count % 100 == 0 {
            NSLog("[投屏] 已发送 %d 段音频，共 %.1f KB（%.0f Hz / %d 声道 / %d 位）",
                  count, Double(bytes) / 1024, sample.format.sampleRate,
                  sample.format.channels, sample.format.bitsPerChannel)
        }
    }

    /// 换了新的连接（重连）时调用：下一段音频会先把参数集补发一遍
    func prepareForNewConnection() {
        lock.lock()
        needConfig = true
        lock.unlock()
    }

    /// 已经发出的音频字节数（界面上显示用）
    var sentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return byteCount
    }
}
