// FakePhone：模拟一台 iPhone 向 Mac 端推流，用于本地验证与演示。
//
// 编译并运行：
//   swiftc -O -o /tmp/fakephone Shared/WireProtocol.swift tools/FakePhone.swift
//   /tmp/fakephone 127.0.0.1 8790
//
// 它使用与真机完全相同的线路协议：hello → 连续 JPEG 帧 → stats，并响应 ping。

import Foundation
import Network
import CoreGraphics
import CoreText
import ImageIO

let hostArg = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "127.0.0.1"
let portArg = CommandLine.arguments.count > 2 ? UInt16(CommandLine.arguments[2])! : Wire.port

let envW = ProcessInfo.processInfo.environment["FAKE_W"].flatMap { Int($0) }
let envH = ProcessInfo.processInfo.environment["FAKE_H"].flatMap { Int($0) }
let frameWidth = envW ?? 360
let frameHeight = envH ?? 780

/// 生成一帧带渐变背景与帧号的 JPEG
func makeFrame(index: Int) -> Data? {
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil,
                              width: frameWidth,
                              height: frameHeight,
                              bitsPerComponent: 8,
                              bytesPerRow: 0,
                              space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }

    // 背景渐变（颜色随帧号缓慢变化）
    let hue = CGFloat(index % 120) / 120.0
    let colors = [
        CGColor(red: 0.05 + hue * 0.4, green: 0.10, blue: 0.35 - hue * 0.2, alpha: 1),
        CGColor(red: 0.02, green: 0.45 + hue * 0.3, blue: 0.55, alpha: 1)
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(gradient,
                               start: CGPoint(x: 0, y: 0),
                               end: CGPoint(x: CGFloat(frameWidth), y: CGFloat(frameHeight)),
                               options: [])
    }

    // 移动的圆点，用来肉眼确认画面在实时刷新
    let phase = Double(index) * 0.12
    let cx = CGFloat(frameWidth) * (0.5 + 0.32 * sin(phase))
    let cy = CGFloat(frameHeight) * (0.5 + 0.32 * cos(phase * 0.8))
    ctx.setFillColor(CGColor(red: 1, green: 0.85, blue: 0.2, alpha: 0.9))
    ctx.fillEllipse(in: CGRect(x: cx - 46, y: cy - 46, width: 92, height: 92))

    // 帧号文字
    let attrs: [NSAttributedString.Key: Any] = [
        kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica-Bold" as CFString, 54, nil),
        kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 1, alpha: 1)
    ]
    let attributed = CFAttributedStringCreate(nil, "#\(index)" as CFString, attrs as CFDictionary)!
    let line = CTLineCreateWithAttributedString(attributed)
    ctx.textPosition = CGPoint(x: 28, y: CGFloat(frameHeight) / 2 - 30)
    CTLineDraw(line, ctx)

    guard let image = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

// MARK: - 连接

let queue = DispatchQueue(label: "fakephone")
let connection = NWConnection(host: NWEndpoint.Host(hostArg),
                              port: NWEndpoint.Port(rawValue: portArg)!,
                              using: .tcp)

let decoder = WireDecoder()
let lock = NSLock()
var frameInFlight = false
let jpegSize = 40_000
/// 定时器必须被强引用持有，否则离开作用域即被取消
var frameTimer: DispatchSourceTimer?

/// 持续接收 Mac 端的 ping / cmd
func receiveLoop() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
        if let data, !data.isEmpty {
            for (type, payload) in decoder.append(data) {
                if type == .ping {
                    let ts = (try? JSONDecoder().decode(TimestampPayload.self, from: payload)) ?? TimestampPayload()
                    connection.send(content: Wire.encodeJSON(.pong, ts), completion: .contentProcessed { _ in })
                } else if type == .cmd {
                    let cmd = (try? JSONDecoder().decode(CmdPayload.self, from: payload)) ?? CmdPayload()
                    print("[FakePhone] 收到指令：\(cmd.action) fps=\(cmd.fps ?? -1) width=\(cmd.maxWidth ?? -1)")
                }
            }
        }
        if error != nil { return }
        if isComplete { return }
        receiveLoop()
    }
}

@main
enum FakePhoneMain {
    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("[FakePhone] 已连接 \(hostArg):\(portArg)")
                var hello = HelloPayload()
                hello.device = "模拟 iPhone 12 Pro Max"
                hello.portraitWidth = 1170
                hello.portraitHeight = 2532
                hello.orientation = 0
                hello.appVersion = "1.0"
                connection.send(content: Wire.encodeJSON(.hello, hello), completion: .contentProcessed { _ in })

                // 3 秒后请求 Mac 端保存当前画面，用于端到端验证
                queue.asyncAfter(deadline: .now() + 3) {
                    var cmd = CmdPayload()
                    cmd.action = "snapshot"
                    connection.send(content: Wire.encodeJSON(.cmd, cmd), completion: .contentProcessed { _ in })
                    print("[FakePhone] 已请求 Mac 端截图")
                }

                // 帧循环：15fps
                var index = 0
                queue.asyncAfter(deadline: .now() + 0.2) {
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.schedule(deadline: .now(), repeating: 1.0 / 15.0)
                    timer.setEventHandler {
                        index += 1
                        guard let jpeg = makeFrame(index: index) else { return }
                        lock.lock()
                        let busy = frameInFlight
                        if !busy { frameInFlight = true }
                        lock.unlock()
                        guard !busy else { return }
                        connection.send(content: Wire.encode(.frame, jpeg), completion: .contentProcessed { error in
                            if let error { print("[FakePhone] 帧发送失败：\(error)") }
                            lock.lock(); frameInFlight = false; lock.unlock()
                        })
                    }
                    frameTimer = timer
                    timer.resume()
                    DispatchQueue.global().async {
                        // 每秒上报一次统计
                        while true {
                            Thread.sleep(forTimeInterval: 1.0)
                            var stats = StatsPayload()
                            stats.fps = 15
                            stats.width = frameWidth
                            stats.height = frameHeight
                            stats.bytes = jpegSize
                            stats.encodeMs = 3
                            connection.send(content: Wire.encodeJSON(.stats, stats), completion: .contentProcessed { _ in })
                        }
                    }
                }
            case .failed(let error):
                print("[FakePhone] 连接失败：\(error.localizedDescription)")
                exit(1)
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveLoop()

        print("[FakePhone] 按 Ctrl+C 结束")
        dispatchMain()
    }
}
