import Foundation
import Network

// ============================================================================
//  模拟 iPhone 端的「声音控制」链路，用来验证 Mac 端的收发
//
//  它按真实 App 的做法工作：
//  1. 以探测连接的身份连上去（带 ProbeQueryPayload：手机当前的静音状态）
//  2. 收到 Mac 的 `setPhoneMuted` 就切换自己的状态，并回报 `phoneMutedState`
//  3. 收到 Mac 的 `computerAudioState` 就记下来
//  4. 主动给 Mac 发 `setComputerAudio`（静音 + 音量），看 Mac 有没有照做
//  5. 再发一次 `queryComputerAudio`，核对 Mac 回的状态
//
//  用法：./audiocontrolprobe [主机] [端口] [--no-apply]
//
//  `--no-apply` 模拟「iPhone 的 App 在后台，改不动系统音量」：
//  手机会同意静音（意图变成静音），但实际状态一直不变，
//  电脑端就应该如实显示「静音还没生效」。
// ============================================================================

@main
struct AudioControlProbe {
    /// 模拟出来的手机静音状态（手机是权威）
    static var phoneMuted = false
    /// 手机系统里真正的静音状态（和意图可能对不上）
    static var phoneMutedActual = false
    /// 模拟出来的手机系统音量
    static var phoneVolume = 0.3
    /// 模拟「指令发不出去」：同意静音但实际音量不变
    static var noApply = false

    static func main() {
        let host = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "127.0.0.1"
        let port = CommandLine.arguments.count > 2
            ? (UInt16(CommandLine.arguments[2]) ?? Wire.port)
            : Wire.port
        noApply = CommandLine.arguments.contains("--no-apply")

        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: .tcp)
        let queue = DispatchQueue(label: "probe")
        let decoder = WireDecoder()

        func stamp() -> String {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            return formatter.string(from: Date())
        }

        func send(_ data: Data) {
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { print("[\(stamp())] 发送失败：\(error)") }
            })
        }

        func sendJSON(_ type: WireType, _ value: some Encodable) {
            send(Wire.encodeJSON(type, value))
        }

        /// 手机回报自己的静音状态（Mac 端靠这个保持两端一致）
        func reportPhoneMuted() {
            var cmd = CmdPayload()
            cmd.action = "phoneMutedState"
            cmd.muted = phoneMuted
            // 连「实际生效了没有」一起报，电脑端才能如实显示
            cmd.actualMuted = phoneMutedActual
            sendJSON(.cmd, cmd)
            print("[\(stamp())] 已回报手机静音状态：意图\(phoneMuted ? "静音" : "响铃中")，"
                  + "实际\(phoneMutedActual ? "静音" : "响铃中")")
        }

        func describe(_ type: WireType, _ payload: Data) -> String {
            switch type {
            case .probeAck:
                let ack = (try? JSONDecoder().decode(ProbeAckPayload.self, from: payload)) ?? ProbeAckPayload()
                return "probeAck(connected=\(ack.connected), live=\(ack.live), "
                    + "broadcasting=\(ack.broadcasting.map { String($0) } ?? "-"), ip=\(ack.ip), "
                    + "computerMuted=\(ack.computerMuted), computerVolume=\(String(format: "%.2f", ack.computerVolume)))"
            case .cmd:
                let cmd = (try? JSONDecoder().decode(CmdPayload.self, from: payload)) ?? CmdPayload()
                var text = "cmd(action=\(cmd.action), muted=\(cmd.muted.map { String($0) } ?? "-"), "
                    + "volume=\(cmd.volume.map { String(format: "%.2f", $0) } ?? "-"))"
                // 收到电脑端的静音请求：照做，然后回报
                if cmd.action == "setPhoneMuted", let muted = cmd.muted {
                    phoneMuted = muted
                    // --no-apply 时模拟「App 在后台，系统音量改不动」
                    if !noApply { phoneMutedActual = muted }
                    text += " → 手机切换为 \(muted ? "静音" : "响铃中")"
                    text += noApply ? "（但系统音量没跟上）" : ""
                    reportPhoneMuted()
                }
                return text
            default:
                return "\(type)"
            }
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                print("[\(stamp())] 已连上 \(host):\(port)")
                // 1. 以探测连接的身份报上手机当前的声音状态
                var query = ProbeQueryPayload()
                query.muted = phoneMuted
                query.actualMuted = phoneMutedActual
                query.volume = phoneVolume
                sendJSON(.probe, query)
                print("[\(stamp())] 已发送 probe（手机：\(phoneMuted ? "静音" : "响铃中")，音量 30%）")

                // 2. 反向控制电脑：静音 + 音量 42%
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    var cmd = CmdPayload()
                    cmd.action = "setComputerAudio"
                    cmd.muted = true
                    cmd.volume = 0.42
                    sendJSON(.cmd, cmd)
                    print("[\(stamp())] 已发送 setComputerAudio（静音，音量 42%）")
                }

                // 2.5 每 2 秒问一次状态（和真实 App 一样），看 broadcasting 怎么变
                for tick in 1...8 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Double(tick) * 2.0) {
                        var query = ProbeQueryPayload()
                        query.muted = phoneMuted
                        query.actualMuted = phoneMutedActual
                        query.volume = phoneVolume
                        sendJSON(.probe, query)
                    }
                }

                // 3. 再问一次电脑当前状态
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    var cmd = CmdPayload()
                    cmd.action = "queryComputerAudio"
                    sendJSON(.cmd, cmd)
                    print("[\(stamp())] 已发送 queryComputerAudio")
                }

                // 4. 模拟手机自己改静音状态（就像用户在手机端点了开关）
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                    phoneMuted = true
                    if !noApply { phoneMutedActual = true }
                    reportPhoneMuted()
                }

                // 5. 可选：模拟手机点「停止投屏」，电脑端应该把 stop 转给广播扩展
                if CommandLine.arguments.contains("--stopbroadcast") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) {
                        var cmd = CmdPayload()
                        cmd.action = "stopBroadcast"
                        sendJSON(.cmd, cmd)
                        print("[\(stamp())] 已发送 stopBroadcast（手机点「停止投屏」）")
                    }
                }

                // 收尾
                DispatchQueue.main.asyncAfter(deadline: .now() + 16) {
                    print("[\(stamp())] 结束")
                    exit(0)
                }
            case .failed(let error):
                print("连接失败：\(error)")
                exit(1)
            default:
                break
            }
        }

        conn.start(queue: queue)

        func receiveLoop() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    for (type, payload) in decoder.append(data) {
                        print("[\(stamp())] 收到：\(describe(type, payload))")
                    }
                }
                if error != nil || isComplete {
                    print("连接结束")
                    exit(0)
                }
                receiveLoop()
            }
        }

        receiveLoop()

        // 不跑运行循环的话 main() 一返回进程就退出了，连接还没建立
        RunLoop.main.run()
    }
}
