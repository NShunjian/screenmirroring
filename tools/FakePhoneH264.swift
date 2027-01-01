import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Network

// ============================================================================
//  模拟一台 iPhone，用 H.264 把画面推给 Mac 端
//
//  没有真机时用它验证 Mac 端完整链路：
//    TCP 连接 → hello → 参数集 → H.264 帧 → Mac 端硬解码 → 窗口显示
//
//  用法：
//    ./scripts/fake-phone-h264.sh [主机] [端口] [宽] [高] [帧率] [秒数] [码率] [保持秒数] [方向] [起始帧模式] [P帧保持秒数]
//
//  参数：主机 端口 宽 高 帧率 持续秒数 码率 保持秒数 方向 起始帧模式 P帧保持秒数
//  「保持秒数」> 0 时，推完流继续保持连接但不再发帧，用来模拟
//  「手机锁屏、广播被系统终止」时那种连接还挂着、画面却停住的状态。
//
//  「起始帧模式」= 1 时，第一帧发的是 P 帧而不是关键帧，用来模拟
//  「电脑端刚连上、解码器还没有参考帧」的真实情况：
//  这时候画面应该是绿的（修复前）或干脆不显示（修复后），
//  等关键帧到了才恢复。
// ============================================================================

@main
struct FakePhoneH264 {
    static func main() {
        // 输出立刻刷出来（重定向到管道时默认是全缓冲，看不到实时日志）
        setvbuf(stdout, nil, _IOLBF, 0)
        let args = CommandLine.arguments
        let host = args.count > 1 ? args[1] : "127.0.0.1"
        let port = args.count > 2 ? (UInt16(args[2]) ?? Wire.port) : Wire.port
        let width = args.count > 3 ? (Int(args[3]) ?? 720) : 720
        let height = args.count > 4 ? (Int(args[4]) ?? 1556) : 1556
        let fps = args.count > 5 ? (Int(args[5]) ?? 15) : 15
        let seconds = args.count > 6 ? (Double(args[6]) ?? 10) : 10
        let bitrate = args.count > 7 ? (Int(args[7]) ?? 2_000_000) : 2_000_000
        let hold = args.count > 8 ? (Double(args[8]) ?? 0) : 0
        /// 上报的画面方向（0 / 90 / 180 / 270），用来验证电脑端会不会跟着转
        let orientation = args.count > 9 ? (Int(args[9]) ?? 0) : 0
        /// 起始帧模式：1 = 第一帧发 P 帧（模拟「电脑端刚连上、解码器没有参考帧」）
        let startWithPFrame = args.count > 10 ? (Int(args[10]) ?? 0) == 1 : false
        /// 先发 P 帧之后停多久才发关键帧（用来在绿屏/空白状态下截图）
        let pFrameHold = args.count > 11 ? (Double(args[11]) ?? 3) : 3
        /// 音频模式：0 = 不发，1 = 连续，2 = 稀疏（段与段之间有空档）
        let audioMode = args.count > 12 ? (Int(args[12]) ?? 0) : 0
        let frameCount = max(1, Int(seconds * Double(fps)))

        print("=== 模拟 iPhone 推 H.264 ===")
        print("目标：\(host):\(port)  分辨率：\(width)×\(height)  帧率：\(fps)  帧数：\(frameCount)")
        if startWithPFrame {
            print("起始帧模式：先发 P 帧（电脑端此时没有参考帧）")
        }
        if audioMode > 0 {
            print("音频模式：\(audioMode == 1 ? "连续" : "稀疏（有空档）")")
        }

        // 1. 建立编码会话
        guard TestEncoder.shared.beginSession(width: width, height: height, bitrate: bitrate, fps: fps) else {
            print("❌ 编码会话创建失败")
            exit(1)
        }
        // 预热一帧：这台机器的硬件编码器是「提交下一帧才吐出上一帧」的流水结构，
        // 先塞一帧再取输出，才能拿到带 SPS/PPS 的关键帧
        guard let warmup = makePixelBuffer(from: makeTestImage(width: width, height: height, phase: 0)),
              let second = makePixelBuffer(from: makeTestImage(width: width, height: height, phase: 0.35)) else {
            print("❌ 无法创建像素缓冲")
            exit(1)
        }
        _ = TestEncoder.shared.encodeFrame(warmup)
        guard let first = TestEncoder.shared.encodeFrame(second) else {
            print("❌ 首帧编码失败")
            exit(1)
        }
        print("参数集就绪：SPS \(first.config.sps.count) 字节，PPS \(first.config.pps.count) 字节")

        // 2. 连上 Mac 端
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let queue = DispatchQueue(label: "com.screenmirroring.fakeh264")

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("已连接，开始推送")
                // 发送循环必须放到别的线程：状态回调跑在连接的队列上，
                // 在这里 sleep 会把连接自己的收发一起堵住。
                Thread.detachNewThread {
                    FakePhoneH264.sendLoop(
                        connection: connection,
                        first: first,
                        width: width,
                        height: height,
                        fps: fps,
                        frameCount: frameCount,
                        hold: hold,
                        orientation: orientation,
                        startWithPFrame: startWithPFrame,
                        pFrameHold: pFrameHold,
                        audioMode: audioMode
                    )
                }
            case .failed(let error):
                print("❌ 连接失败：\(error.localizedDescription)")
                exit(1)
            case .waiting(let error):
                print("等待中：\(error.localizedDescription)")
            default:
                break
            }
        }

        connection.start(queue: queue)
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
            print("超时退出")
            exit(1)
        }
        RunLoop.main.run()
    }

    /// 按帧率节奏边编码边推流
    private static func sendLoop(
        connection: NWConnection,
        first: TestEncoder.Output,
        width: Int,
        height: Int,
        fps: Int,
        frameCount: Int,
        hold: Double,
        orientation: Int,
        startWithPFrame: Bool,
        pFrameHold: Double,
        audioMode: Int
    ) {
        var sent = 0
        var sentBytes = 0

        // 音频另起一条线程发，和视频互不干扰（要在推流开始时就起来）
        if audioMode > 0 {
            let duration = Double(frameCount) / Double(max(1, fps))
            Thread.detachNewThread {
                FakePhoneH264.sendAudio(connection: connection, mode: audioMode, duration: duration)
            }
        }

        // hello：告诉 Mac 端设备信息与编码方式
        var hello = HelloPayload()
        hello.device = "模拟 iPhone (H.264)"
        hello.portraitWidth = first.config.width
        hello.portraitHeight = first.config.height
        hello.orientation = orientation
        hello.appVersion = "fake-1.0"
        hello.codec = "h264"
        let helloData = (try? JSONEncoder().encode(hello)) ?? Data()
        connection.send(content: Wire.encode(.hello, helloData), completion: .contentProcessed { _ in })

        // 参数集：分辨率与 SPS/PPS
        connection.send(
            content: Wire.encode(.videoConfig, first.config.encode()),
            completion: .contentProcessed { _ in }
        )

        // 首帧已经编好，先发出去
        if startWithPFrame {
            // 模拟「重连后第一帧是 P 帧」：电脑端刚建好解码器，手里没有参考帧。
            // 硬件编码器刚启动时会连着吐好几个 IDR，所以一直编到真的拿到 P 帧为止。
            var pFrame: TestEncoder.Output?
            for index in 0..<40 {
                let image = makeTestImage(width: width, height: height, phase: 0.7 + Double(index) * 0.35)
                guard let buffer = makePixelBuffer(from: image),
                      let output = TestEncoder.shared.encodeFrame(buffer) else { continue }
                if !nalTypes(output.sample).contains(5) {
                    pFrame = output
                    break
                }
            }
            guard let pFrame else {
                print("❌ 编不出 P 帧")
                exit(1)
            }
            let nals = nalTypes(pFrame.sample).map { nalName($0) }.joined(separator: ",")
            connection.send(
                content: Wire.encode(.videoFrame, pFrame.sample),
                completion: .contentProcessed { error in
                    if let error { print("发送失败：\(error.localizedDescription)") }
                }
            )
            print("已发出 P 帧（\(pFrame.sample.count) 字节，NAL: \(nals)），等待 \(pFrameHold) 秒再发关键帧")
            fflush(stdout)
            Thread.sleep(forTimeInterval: pFrameHold)
        }

        connection.send(
            content: Wire.encode(.videoFrame, first.sample),
            completion: .contentProcessed { error in
                if let error { print("发送失败：\(error.localizedDescription)") }
            }
        )
        sent = 1
        sentBytes += first.sample.count

        // 剩下的帧边编边发（从第 3 帧开始，前两帧已经用来预热和取参数集）
        for index in 2..<max(1, frameCount) {
            let image = makeTestImage(width: width, height: height, phase: Double(index) * 0.35)
            guard let buffer = makePixelBuffer(from: image),
                  let output = TestEncoder.shared.encodeFrame(buffer) else { continue }
            connection.send(
                content: Wire.encode(.videoFrame, output.sample),
                completion: .contentProcessed { error in
                    if let error { print("发送失败：\(error.localizedDescription)") }
                }
            )
            sent += 1
            sentBytes += output.sample.count
            if sent % 30 == 0 {
                print("已发送 \(sent) 帧，累计 \(sentBytes / 1024) KB")
            }
            Thread.sleep(forTimeInterval: 1.0 / Double(fps))
        }

        let rate = Double(sentBytes) / max(0.001, Double(sent) / Double(fps))
        print(String(format: "推送结束：%d 帧，平均码率 %.0f kbps", sent, rate / 1000))
        fflush(stdout)

        if hold > 0 {
            // 保持连接但不再发帧：模拟「手机锁屏、广播被系统终止」时的中间态
            print("保持连接 \(hold) 秒（不再发送新帧）…")
            Thread.sleep(forTimeInterval: hold)
        }
        Thread.sleep(forTimeInterval: 0.5)
        exit(0)
    }

    /// 发测试音频（440Hz 正弦波，单声道 16 位）
    ///
    /// mode = 1：连续发送；mode = 2：每 0.5 秒才来一段，
    /// 用来验证电脑端会不会在空档里补静音（真实系统广播里的 App 声音就是这样的）。
    private static func sendAudio(connection: NWConnection, mode: Int, duration: Double) {
        let sampleRate = 44100.0
        let framesPerChunk = 882   // 20 毫秒
        let chunkDuration = Double(framesPerChunk) / sampleRate

        var format = AudioFormatInfo()
        format.sampleRate = sampleRate
        format.channels = 1
        format.bitsPerChannel = 16
        format.flags = UInt32(kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)
        format.bytesPerFrame = 2
        format.bytesPerPacket = 2
        format.framesPerPacket = 1
        connection.send(
            content: Wire.encode(.audioConfig, format.encode()),
            completion: .contentProcessed { _ in }
        )
        print("已发送音频参数：\(Int(sampleRate)) Hz / 1 声道 / 16 位")

        var pts = 0.0
        var sent = 0
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            if mode == 2 {
                // 稀疏：每段之间空 480 毫秒
                Thread.sleep(forTimeInterval: 0.48)
            }
            var chunk = AudioChunk()
            chunk.pts = pts
            chunk.pcm = sineWave(frames: framesPerChunk, sampleRate: sampleRate, frequency: 440)
            connection.send(
                content: Wire.encode(.audio, chunk.encode()),
                completion: .contentProcessed { _ in }
            )
            sent += 1
            if sent % 50 == 0 {
                print("已发送 \(sent) 段音频")
                fflush(stdout)
            }
            // 稀疏模式：时间戳按真实间隔跳进（中间那段是空的），
            // 电脑端要靠它补静音；连续模式：时间戳跟着音频长度走。
            pts += (mode == 2) ? 0.5 : chunkDuration
            if mode != 2 {
                Thread.sleep(forTimeInterval: chunkDuration)
            }
        }
        print("音频发送结束：共 \(sent) 段")
        fflush(stdout)
    }

    /// 生成一段 440Hz 正弦波（16 位单声道）
    private static func sineWave(frames: Int, sampleRate: Double, frequency: Double) -> Data {
        var pcm = Data(count: frames * 2)
        pcm.withUnsafeMutableBytes { raw in
            guard let ptr = raw.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<frames {
                let t = Double(i) / sampleRate
                let value = sin(2 * Double.pi * frequency * t) * 12000
                ptr[i] = Int16(value)
            }
        }
        return pcm
    }

    /// 解析 AVCC 访问单元里的 NAL 类型
    private static func nalTypes(_ data: Data) -> [UInt8] {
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

    private static func nalName(_ type: UInt8) -> String {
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
