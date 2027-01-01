import Foundation
import AudioToolbox
import CoreMedia

// ============================================================================
//  电脑端的音频播放
//
//  这里用标准的「抖动缓冲」来播，而不是死追手机端的时间戳：
//
//     - 收到的音频先进缓冲，缓冲里始终留一小段（targetBuffer）再开始播，
//      网络抖动被这一段吸收掉
//    - 播放时只播「超出目标缓冲」的部分，缓冲因此永远不会见底
//    - 缓冲超过上限就丢最旧的，始终贴着实时，不让延迟越积越大
//
//  为什么不用手机端的时间戳来对轴（以前就是这么写的）：
//  iOS 的音频采集时钟和音频内容并不同步——在真机上量到过「内容是实时的，
//  但时间戳时钟只走了 0.9 倍」。死追时间戳会把正常的音频当成过期数据丢掉，
//  丢着丢着缓冲就空了，听起来断断续续；在手机上按一下音量键会重启音频采集、
//  换掉时间戳基准，正好最容易踩中这个问题。
//  抖动缓冲完全不依赖时间戳，采集端再怎么抖都影响不到播放。
//
//  播放用 AudioQueue：它自己按设备速率把缓冲区排好顺序，
//  回调里我们只管往里填数据，填不上的地方就是静音。
// ============================================================================

/// 电脑端的 PCM 播放器
final class AudioPlayer {
    /// 音频队列的回调与生命周期都在这条**串行**队列上
    ///
    /// AudioQueue 的回调和释放不能并发：之前在服务端队列建队列、在主线程释放，
    /// 实测直接 EXC_BAD_ACCESS 崩在 AudioQueueDispose 里。
    /// 让建队列、停队列、释放队列、回调全都跑在同一条串行队列上，就彻底不会撞车。
    private let audioQueue = DispatchQueue(label: "com.screenmirroring.audioplayer")

    private var audioQueueRef: AudioQueueRef?
    private var format: AudioFormatInfo?
    /// 每个缓冲区的帧数
    private let framesPerBuffer = 1024
    /// 预分配的缓冲区（实时回调里不再分配内存）
    private var buffers: [AudioQueueBufferRef] = []
    /// 队列正在被拆掉：回调看到它就直接返回，别再碰缓冲区
    private var tearingDown = false

    /// 待播放的音频段（按到达顺序）
    private var pending: [(pts: Double, pcm: Data)] = []
    /// 待播放的总字节数
    private var pendingBytes = 0
    /// 抖动缓冲是否已经攒够、开始播了
    private var primed = false
    /// 缓冲水位统计（诊断用）
    private var bufferMinBytes = Int.max
    private var bufferMaxBytes = 0
    private var bufferSumBytes: Int = 0
    private var bufferSamples = 0
    /// 目标缓冲：手里始终留这么多音频再播，用来吸收网络抖动
    ///
    /// 120 毫秒左右：既能盖住局域网抖动，又不至于让声音明显落后于画面。
    private var targetBufferBytes: Int = 10_584
    /// 缓冲上限：超过就把最旧的丢掉，保证声音贴着实时
    private var maxBufferBytes: Int = 88_200

    private let lock = NSLock()
    /// 音量（0~1）
    private var volume: Float = 1
    /// 静音
    private var muted = false

    /// 收到多少段音频、累计多少字节（界面上显示用）
    private var chunkCount = 0
    private var byteCount = 0
    /// 最近一次收到的音频时间戳（界面上显示用）
    private var lastPTS: Double = 0
    /// 渲染回调被调了多少次
    ///
    /// 诊断用：喂 0 字节的缓冲区会把 AudioQueue 直接喂死，
    /// 那之后这个计数就停住不动了（而 `kAudioQueueProperty_IsRunning`
    /// 仍然报「运行中」，光看它发现不了问题）。
    private var renderCount: Int = 0

    // MARK: - 诊断统计

    /// 为了补空档而插入的静音总时长（秒）
    private var silenceSeconds: Double = 0
    /// 补过几次空档
    private var gapCount: Int = 0
    /// 因为「来晚了」而被掐掉的字节数
    private var droppedBytes: Int = 0
    /// 缓冲里没东西可播、只能填静音的次数（真正的断流）
    private var underrunCount: Int = 0
    /// 上次打统计的时间
    private var lastStatsLog: CFAbsoluteTime = 0
    /// 统计日志的间隔（秒）
    private let statsLogInterval: CFAbsoluteTime = 5
    /// 第一段音频的时间戳
    private var firstPTS: Double = 0
    /// 最近一段音频的时间戳
    private var lastChunkPTS: Double = 0
    /// 第一段音频到达时的墙上时间
    private var firstArrival: CFAbsoluteTime = 0

    // MARK: - 对外接口

    /// 收到新的音频参数：格式变了就重建播放队列
    func setFormat(_ info: AudioFormatInfo) {
        lock.lock()
        let changed = format != info
        if changed {
            format = info
            pending.removeAll()
            pendingBytes = 0
            primed = false
            // 目标缓冲按采样率算：攒够 80 毫秒就开始播，缓冲上限 200 毫秒。
            // 上限压得小是为了让声音贴着实时（上限 1 秒的时候声音会落后画面近 1 秒）。
            let bytesPerSecond = max(1, info.bytesPerSecond)
            targetBufferBytes = bytesPerSecond * 80 / 1000
            maxBufferBytes = bytesPerSecond * 200 / 1000
        }
        lock.unlock()
        guard changed else { return }
        audioQueue.async { [weak self] in
            self?.rebuildQueue(with: info)
        }
    }

    /// 收到一段音频
    func enqueue(_ chunk: AudioChunk) {
        lock.lock()
        chunkCount += 1
        byteCount += chunk.pcm.count
        lastPTS = chunk.pts
        // 记录时间轴的跨度，用来对比「内容时长」「时间戳跨度」「墙上时间」
        if firstArrival == 0 {
            firstArrival = CFAbsoluteTimeGetCurrent()
            firstPTS = chunk.pts
        }
        let previousPTS = lastChunkPTS
        lastChunkPTS = chunk.pts
        // 静音期间不缓存音频：缓存下来也只是过期数据，
        // 取消静音时直接丢掉，重新开始缓冲就能马上出声。
        if !muted {
            // 采集端重启会让时间戳跳回去（手机上按音量键就会这样）。
            // 这种情况下把旧缓冲清掉，免得把旧时间轴的音频混着播出来。
            if !pending.isEmpty, chunk.pts + 0.1 < previousPTS {
                let stale = pendingBytes
                pending.removeAll()
                pendingBytes = 0
                droppedBytes += stale
                NSLog("[投屏] 音频：检测到时间戳回跳（%.3f → %.3f），已清空 %d 字节旧缓冲",
                      previousPTS, chunk.pts, stale)
            }
            pending.append((pts: chunk.pts, pcm: chunk.pcm))
            pendingBytes += chunk.pcm.count
            // 缓冲太多就丢最旧的：声音要贴着实时，不能让延迟越积越大
            while pendingBytes > maxBufferBytes, pending.count > 1 {
                let drop = pending.removeFirst()
                pendingBytes -= drop.pcm.count
                droppedBytes += drop.pcm.count
            }
        }
        lock.unlock()
    }

    /// 设置音量（0~1）
    func setVolume(_ value: Float) {
        lock.lock()
        volume = min(1, max(0, value))
        lock.unlock()
    }

    /// 静音开关
    func setMuted(_ value: Bool) {
        lock.lock()
        muted = value
        if value {
            // 静音：把积压的音频丢掉，取消静音后重新缓冲。
            // 这样不会在取消静音之后先来一段旧声音。
            pending.removeAll()
            pendingBytes = 0
            primed = false
        }
        lock.unlock()
    }

    var isMuted: Bool { lock.withLock { muted } }
    var currentVolume: Float { lock.withLock { volume } }
    var receivedChunks: Int { lock.withLock { chunkCount } }
    var receivedBytes: Int { lock.withLock { byteCount } }
    var lastTimestamp: Double { lock.withLock { lastPTS } }
    /// 有没有真的在播（收到过音频且队列起来了）
    var isPlaying: Bool { audioQueueRef != nil }
    /// 播放队列是不是还在运行
    ///
    /// 注意：这个状态**不可信**。队列被 0 字节的缓冲区喂死之后，
    /// 它照样报「运行中」，但渲染回调其实一次都不会再来。
    /// 判断声音还在不在，要看 `renders` 有没有继续增长。
    var queueRunning: Bool {
        guard let q = audioQueueRef else { return false }
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioQueueGetProperty(q, kAudioQueueProperty_IsRunning, &running, &size)
        guard status == noErr else { return false }
        return running != 0
    }
    /// 当前音频格式（界面上显示用）
    var formatDescription: String {
        guard let format = lock.withLock({ self.format }) else { return "—" }
        return "\(Int(format.sampleRate)) Hz · \(format.channels) 声道 · \(format.bitsPerChannel) 位"
    }
    /// 渲染回调次数（诊断用）
    var renders: Int { lock.withLock { renderCount } }

    /// 停止播放并释放（连接断开时调用）
    func stop() {
        lock.lock()
        pending.removeAll()
        pendingBytes = 0
        primed = false
        chunkCount = 0
        byteCount = 0
        lock.unlock()
        audioQueue.async { [weak self] in
            self?.teardownQueue()
        }
    }

    deinit {
        // 释放要跟建队列在同一条队列上；这里同步等一下，
        // 免得 App 退出时队列还在回调里访问已经释放的东西
        audioQueue.sync { [weak self] in
            self?.teardownQueue()
        }
    }

    // MARK: - AudioQueue

    /// 重建播放队列（只在音频队列那条串行队列上调用）
    private func rebuildQueue(with format: AudioFormatInfo) {
        teardownQueue()

        var asbd = format.asbd
        var queueRef: AudioQueueRef?
        // 用 dispatch queue 版的 API：回调就跑在我们自己指定的串行队列上，
        // 这样回调和释放天然互斥。
        let status = AudioQueueNewOutputWithDispatchQueue(
            &queueRef,
            &asbd,
            0,
            audioQueue,
            { [weak self] _, inBuffer in
                guard let self else { return }
                self.fill(inBuffer)
            }
        )
        guard status == noErr, let queueRef else {
            NSLog("[投屏] 音频播放队列创建失败：%d", status)
            return
        }
        audioQueueRef = queueRef
        tearingDown = false

        // 预分配几个缓冲区并全部塞进队列，播放头才不会断
        //
        // 注意：AudioQueueAllocateBuffer 的尺寸参数是**字节数**，不是帧数。
        // 之前按帧数分配却按帧数×每帧字节去写，直接堆越界，
        // 崩溃发生在 AudioQueueDispose 释放缓冲区的时候（离现场很远，很难查）。
        let bufferBytes = framesPerBuffer * Int(format.bytesPerFrame)
        buffers.removeAll()
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            guard AudioQueueAllocateBuffer(queueRef, UInt32(bufferBytes), &buffer) == noErr,
                  let buffer else { continue }
            buffer.pointee.mAudioDataByteSize = UInt32(bufferBytes)
            AudioQueueEnqueueBuffer(queueRef, buffer, 0, nil)
            buffers.append(buffer)
        }
        AudioQueueStart(queueRef, nil)
        NSLog("[投屏] 音频播放已就绪：%.0f Hz / %d 声道 / %d 位",
              format.sampleRate, format.channels, format.bitsPerChannel)
    }

    /// 拆掉播放队列（只在音频队列那条串行队列上调用）
    private func teardownQueue() {
        guard let q = audioQueueRef else { return }
        audioQueueRef = nil
        // 先告诉回调别再往队列里塞东西
        tearingDown = true
        AudioQueueStop(q, true)
        // 释放队列时它会自动把关联的缓冲区一起释放
        buffers.removeAll()
        AudioQueueDispose(q, true)
    }

    /// 填满一个刚播完的缓冲区并重新入队（在音频队列那条串行队列上执行）
    private func fill(_ buffer: AudioQueueBufferRef) {
        guard let q = audioQueueRef, !tearingDown else { return }
        let raw = buffer.pointee.mAudioData
        let capacity = Int(buffer.pointee.mAudioDataByteSize)

        lock.lock()
        renderCount += 1
        bufferMinBytes = min(bufferMinBytes, pendingBytes)
        bufferMaxBytes = max(bufferMaxBytes, pendingBytes)
        bufferSumBytes += pendingBytes
        bufferSamples += 1
        let volume = self.volume
        let muted = self.muted
        let info = self.format
        let bytesPerFrame = max(1, Int(info?.bytesPerFrame ?? 2))
        let framesNeeded = capacity / bytesPerFrame
        let wantBytes = framesNeeded * bytesPerFrame
        var written = 0

        if let info, !muted {
            // 抖动缓冲：先攒够一整块再开始播，播的时候只从缓冲里取，
            // 缓冲见底就插静音并重新攒。
            //
            // 这样网络抖动被缓冲吸收掉，声音是连续的；
            // 而且完全不看手机端的时间戳，采集端时钟怎么抖都影响不到播放。
            if !primed, pendingBytes >= targetBufferBytes {
                primed = true
            }

            var playBytes = 0
            if primed {
                if pendingBytes >= wantBytes {
                    playBytes = wantBytes
                } else {
                    // 不够一整块就继续攒：宁可用静音顶着，
                    // 也不要播半截音频（半截 + 静音会造成明显的断裂声）
                    underrunCount += 1
                    primed = false
                }
            }

            var remaining = playBytes
            while remaining > 0, let head = pending.first {
                let take = min(remaining, head.pcm.count)
                let end = head.pcm.startIndex + take
                let source = head.pcm.subdata(in: (head.pcm.startIndex)..<end)
                copy(source, into: raw, offset: written, capacity: capacity, format: info, volume: volume)
                written += take
                remaining -= take
                pendingBytes -= take
                if take >= head.pcm.count {
                    pending.removeFirst()
                } else {
                    let rest = head.pcm.subdata(in: (head.pcm.startIndex + take)..<head.pcm.endIndex)
                    pending[0] = (pts: head.pts, pcm: rest)
                }
            }

            // 剩下的用静音补齐（缓冲没攒够时整段都是静音）
            if written < wantBytes {
                let silenceBytes = wantBytes - written
                writeSilence(into: raw, offset: written, capacity: capacity, frames: silenceBytes, bytesPerFrame: bytesPerFrame)
                written += silenceBytes
                silenceSeconds += Double(silenceBytes) / Double(bytesPerFrame) / info.sampleRate
                gapCount += 1
            }
        } else {
            // 静音（或还没收到音频参数）：整段写静音。
            //
            // 关键点：缓冲区长度必须填满。之前静音时把 mAudioDataByteSize
            // 设成 0 就入队，AudioQueue 认为这一帧没有数据，整条队列就停了，
            // 之后再打开「播放手机声音」也没有声音——这正是那个开关来回切一次
            // 就哑掉的原因。写满静音，队列会一直跑着，开关随时能恢复。
            writeSilence(into: raw, offset: 0, capacity: capacity, frames: framesNeeded, bytesPerFrame: bytesPerFrame)
            written = framesNeeded * bytesPerFrame
        }

        lock.unlock()

        buffer.pointee.mAudioDataByteSize = UInt32(written)
        AudioQueueEnqueueBuffer(q, buffer, 0, nil)
        logStatsIfNeeded()
    }

    /// 每隔两秒打一条音频统计（诊断断续用）
    private func logStatsIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        defer { lock.unlock() }
        guard now - lastStatsLog >= statsLogInterval else { return }
        lastStatsLog = now

        // 三个时间尺度放在一起看，就能判断是「内容来得慢」还是「时间戳被压缩」：
        //   内容时长 = 收到的字节 ÷ 每秒字节数
        //   时间戳跨度 = 最后一个 PTS − 第一个 PTS
        //   墙上时间 = 现在 − 第一段到达的时刻
        let bytesPerSecond = max(1, format?.bytesPerSecond ?? 88_200)
        let contentSeconds = Double(byteCount) / Double(bytesPerSecond)
        let ptsSpan = lastChunkPTS - firstPTS
        let wallSpan = firstArrival > 0 ? now - firstArrival : 0
        let avgBytesPerChunk = chunkCount > 0 ? Double(byteCount) / Double(chunkCount) : 0

        NSLog("[投屏] 音频统计：收到 %d 段 · %.1f KB（每段 %.0f 字节）· 内容 %.1f 秒 / 墙上 %.1f 秒 · 缓冲 %.0f~%.0f ms（现 %.0f ms）· 补静音 %.2f 秒 · 溢出丢弃 %d 字节 · 断流 %d 次",
              chunkCount, Double(byteCount) / 1024, avgBytesPerChunk, contentSeconds, wallSpan,
              Double(bufferMinBytes) / 88.2, Double(bufferMaxBytes) / 88.2, Double(pendingBytes) / 88.2,
              silenceSeconds, droppedBytes, underrunCount)
    }

    // MARK: - 写入

    /// 写静音
    private func writeSilence(
        into raw: UnsafeMutableRawPointer,
        offset: Int,
        capacity: Int,
        frames: Int,
        bytesPerFrame: Int
    ) {
        let bytes = frames * max(1, bytesPerFrame)
        let count = min(bytes, max(0, capacity - offset))
        guard count > 0 else { return }
        raw.advanced(by: offset).initializeMemory(as: UInt8.self, repeating: 0, count: count)
    }

    /// 拷贝 PCM 并按音量缩放
    private func copy(
        _ source: Data,
        into raw: UnsafeMutableRawPointer,
        offset: Int,
        capacity: Int,
        format: AudioFormatInfo,
        volume: Float
    ) {
        let count = min(source.count, max(0, capacity - offset))
        guard count > 0 else { return }
        let dst = raw.advanced(by: offset).assumingMemoryBound(to: UInt8.self)

        if format.isFloat, format.bitsPerChannel == 32 {
            let samples = count / 4
            source.withUnsafeBytes { srcRaw in
                guard let src = srcRaw.bindMemory(to: Float.self).baseAddress else { return }
                for i in 0..<samples {
                    let value = src[i] * volume
                    dst.advanced(by: i * 4).withMemoryRebound(to: Float.self, capacity: 1) {
                        $0.pointee = value
                    }
                }
            }
            return
        }

        if format.bitsPerChannel == 16 {
            let samples = count / 2
            source.withUnsafeBytes { srcRaw in
                guard let src = srcRaw.bindMemory(to: Int16.self).baseAddress else { return }
                for i in 0..<samples {
                    let scaled = max(-32768, min(32767, Int(Float(src[i]) * volume)))
                    dst.advanced(by: i * 2).withMemoryRebound(to: Int16.self, capacity: 1) {
                        $0.pointee = Int16(scaled)
                    }
                }
            }
            return
        }

        // 其它位深：原样拷贝（不做音量缩放）
        source.withUnsafeBytes { srcRaw in
            guard let src = srcRaw.baseAddress else { return }
            memcpy(dst, src, count)
        }
    }
}
