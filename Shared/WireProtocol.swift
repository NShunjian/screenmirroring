import Foundation

// 投屏线路协议（iPhone 端与 Mac 端共用）
//
// TCP 流上的消息格式：
//   [1 字节 类型][4 字节 大端长度][负载字节]
//
// 负载按类型解释：
//   hello / stats / cmd / ping / pong → UTF-8 JSON
//   frame                              → JPEG 图像数据（兼容老版本）
//   videoConfig                        → H.264 参数集（宽高 + SPS + PPS）
//   videoFrame                         → H.264 访问单元（AVCC，长度前缀 NAL）
//   audioConfig                        → PCM 音频参数（采样率/声道/位深/格式标志）
//   audio                              → 一段 PCM 音频（8 字节时间戳 + 原始字节）

enum WireType: UInt8 {
    case hello = 1      // iPhone → Mac：设备信息
    case frame = 2      // iPhone → Mac：一帧 JPEG
    case stats = 3      // iPhone → Mac：帧率等统计
    case cmd = 4        // Mac → iPhone：控制指令
    case ping = 5       // Mac → iPhone：测延迟
    case pong = 6       // iPhone → Mac：回显
    case videoConfig = 7 // iPhone → Mac：H.264 参数集（编码器重建或分辨率变化时发）
    case videoFrame = 8  // iPhone → Mac：一帧 H.264
    case probe = 9      // iPhone → Mac：查询接收端状态（这条连接不推画面）
    case probeAck = 10  // Mac → iPhone：状态查询的答复
    case audioConfig = 11 // iPhone → Mac：PCM 音频参数（采样率/声道/位深等）
    case audio = 12      // iPhone → Mac：一段 PCM 音频（8 字节时间戳 + 原始字节）
}

enum Wire {
    /// 数据端口
    static let port: UInt16 = 8790
    /// Bonjour 服务类型，iPhone 端靠它自动发现 Mac
    static let bonjourType = "_mirrorscreen._tcp"

    static func encode(_ type: WireType, _ payload: Data) -> Data {
        var out = Data()
        out.append(type.rawValue)
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func encodeJSON(_ type: WireType, _ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(value)) ?? Data()
        return encode(type, data)
    }
}

/// 增量解码器：把 TCP 字节流切成一条条完整消息
final class WireDecoder {
    private var buffer = Data()

    /// 追加数据并返回解析出的消息
    func append(_ data: Data) -> [(WireType, Data)] {
        buffer.append(data)
        var out: [(WireType, Data)] = []
        while buffer.count >= 5 {
            let typeByte = buffer[buffer.startIndex]
            guard let type = WireType(rawValue: typeByte) else {
                // 协议错位，丢弃整个缓冲重新同步
                buffer.removeAll()
                break
            }
            let lenOffset = buffer.startIndex + 1
            var len: UInt32 = 0
            for i in 0..<4 {
                len = (len << 8) | UInt32(buffer[lenOffset + i])
            }
            let headerLen = 5
            guard buffer.count >= headerLen + Int(len) else { break }
            let payloadStart = buffer.index(buffer.startIndex, offsetBy: headerLen)
            let payloadEnd = buffer.index(payloadStart, offsetBy: Int(len))
            out.append((type, Data(buffer[payloadStart..<payloadEnd])))
            buffer.removeSubrange(buffer.startIndex..<payloadEnd)
        }
        return out
    }
}

// MARK: - 消息体

/// iPhone 端连接时上报的设备信息
struct HelloPayload: Codable {
    var device: String = ""          // 设备名，例如 iPhone 12 Pro Max
    var portraitWidth: Int = 0       // 屏幕竖屏原始宽度（像素）
    var portraitHeight: Int = 0
    var orientation: Int = 0         // 连接时手机方向：0 / 90 / 180 / 270
    var appVersion: String = ""
    var codec: String = "jpeg"       // 画面编码：h264 / jpeg
}

/// H.264 流的参数集
///
/// 线上格式（全部大端）：
///   [4B 宽][4B 高][4B SPS 长度][SPS][4B PPS 长度][PPS]
///
/// SPS/PPS 是 H.264 硬解的必备信息：解码器要用它们构造
/// CMVideoFormatDescription，缺了就解不出任何一帧。
struct VideoConfigPayload: Equatable {
    var width: Int = 0
    var height: Int = 0
    var sps: Data = Data()
    var pps: Data = Data()

    func encode() -> Data {
        var out = Data()
        out.appendBigEndian(UInt32(max(0, width)))
        out.appendBigEndian(UInt32(max(0, height)))
        out.appendBigEndian(UInt32(sps.count))
        out.append(sps)
        out.appendBigEndian(UInt32(pps.count))
        out.append(pps)
        return out
    }

    static func decode(_ data: Data) -> VideoConfigPayload? {
        var cursor = 0
        func nextUInt32() -> UInt32? {
            guard cursor + 4 <= data.count else { return nil }
            var value: UInt32 = 0
            for _ in 0..<4 {
                value = (value << 8) | UInt32(data[data.startIndex + cursor])
                cursor += 1
            }
            return value
        }
        guard let width = nextUInt32(),
              let height = nextUInt32(),
              let spsLen = nextUInt32() else { return nil }
        guard cursor + Int(spsLen) <= data.count else { return nil }
        let sps = data.subdata(in: (data.startIndex + cursor)..<(data.startIndex + cursor + Int(spsLen)))
        cursor += Int(spsLen)
        guard let ppsLen = nextUInt32() else { return nil }
        guard cursor + Int(ppsLen) <= data.count else { return nil }
        let pps = data.subdata(in: (data.startIndex + cursor)..<(data.startIndex + cursor + Int(ppsLen)))

        var payload = VideoConfigPayload()
        payload.width = Int(width)
        payload.height = Int(height)
        payload.sps = sps
        payload.pps = pps
        return payload
    }
}

extension Data {
    /// 追加 4 字节大端整数（线路协议里的长度与尺寸都用大端）
    mutating func appendBigEndian(_ value: UInt32) {
        var be = value.bigEndian
        // 注意：Data 自己有实例方法 withUnsafeBytes，这里必须显式用 Swift 的全局函数
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}

/// iPhone 端周期上报的统计信息
struct StatsPayload: Codable {
    var fps: Double = 0
    var width: Int = 0               // 当前帧宽
    var height: Int = 0
    var bytes: Int = 0               // 单帧字节数
    var encodeMs: Double = 0         // 单帧编码耗时
}

/// 双方互发的控制指令
///
/// TCP 是全双工的：同一套 `cmd` 消息两个方向都能用。
///
/// - Mac → iPhone
///   - `setQuality`：画质/帧率
///   - `stop`：停止投屏
///   - `requestKeyFrame`：补一个关键帧
///   - `setPhoneMuted`：把手机自己静音（`muted`）
///   - `computerAudioState`：电脑把自己的播放状态告诉手机（`muted` / `volume`）
/// - iPhone → Mac
///   - `snapshot`：让电脑截图
///   - `setComputerAudio`：控制电脑自己的播放（`muted` / `volume`）
///   - `queryComputerAudio`：问电脑当前的播放状态
struct CmdPayload: Codable {
    var action: String = ""
    var fps: Int?
    var maxWidth: Int?
    var quality: Double?
    /// 静音开关
    ///
    /// - `setPhoneMuted`（Mac → 手机）：手机把自己静音
    /// - `setComputerAudio` / `computerAudioState`：电脑把自己的播放静音
    var muted: Bool?
    /// 手机系统里真正的静音状态（与 `muted` 不一致 = 指令还没落地）
    ///
    /// 只有手机 → 电脑的方向会用（`phoneMutedState`）。
    var actualMuted: Bool?
    /// 音量（0~1）
    ///
    /// - `setComputerAudio`（手机 → Mac）：电脑的播放音量
    /// - `computerAudioState`（Mac → 手机）：电脑当前的播放音量
    var volume: Double?
    /// 排查用的状态快照（手机 → 电脑）
    ///
    /// 手机把自己改系统音量时的真实情况报过来（App 前台/后台、有没有滑块、
    /// 系统音量实际多少、上次失败在哪），电脑端直接打进日志，
    /// 免得真机在后台时只能靠猜。
    var diagnostics: String?
}

/// 测延迟用的时间戳
struct TimestampPayload: Codable {
    var t: Double = 0
}

/// iPhone 端在「状态查询」里附带的手机当前声音状态
///
/// 电脑端靠它显示「手机现在是不是静音的」，不用反过来问。
struct ProbeQueryPayload: Codable {
    /// 手机当前的静音状态（两端共享的那一份）
    var muted: Bool = false
    /// 手机系统里真正的状态
    ///
    /// 和 `muted` 不一致说明「要静音」的指令还没落地
    /// （App 在后台时改不动系统音量），电脑端要如实显示出来。
    var actualMuted: Bool = false
    /// 手机当前的系统音量（0~1）
    var volume: Double = 1
    /// 排查用的状态快照（手机 → 电脑），同 `CmdPayload.diagnostics`
    var diagnostics: String?
}

/// Mac 端回答「状态查询」的结果
///
/// iPhone 的 App 在系统广播模式下不持有上传连接（画面由扩展独占上传），
/// 所以没法从连上与否判断「电脑在不在」「画面上没上」。App 会另开一条
/// 只查状态、不推画面的探测连接，用这个结构回答。
struct ProbeAckPayload: Codable {
    /// 是否有 iPhone 已经接入
    var connected: Bool = false
    /// 接入设备的显示名
    var device: String = ""
    /// 画面是不是新鲜的（手机锁屏后画面会停住）
    var live: Bool = false
    /// 接收端本机的局域网地址
    var ip: String = ""
    /// 接收端主机名
    var host: String = ""
    /// 接收端当前是不是静音的（手机端用来显示「静音电脑」的真实状态）
    var computerMuted: Bool = false
    /// 接收端当前的播放音量（0~1）
    var computerVolume: Double = 1
    /// 接收端测到的网络延迟（毫秒，0 = 还没测出来）
    var latencyMs: Double = 0
    /// 手机的广播扩展是不是真的在跑（画面正在上传）
    ///
    /// App 自己看不到后台的广播扩展，只能靠「本机屏幕是不是被采集」来猜，
    /// 一猜错就会把刚压下去的静音又放出来（静音开关自己跳来跳去）。
    /// 电脑端能看到广播扩展的连接，它说了算。
    ///
    /// nil = 对方是旧版本，不支持这个字段（这时候继续用本机的启发式判断）。
    var broadcasting: Bool?
}

extension ProbeAckPayload {
    /// 容错解码：哪个字段没给就当没这个字段
    ///
    /// 手机端和电脑端不总是同时升级的：
    /// 新手机端碰上旧电脑端时，合成出来的 `init(from:)` 会因为「少了某个字段」
    /// 直接抛 `keyNotFound`，整个状态包都解不出来（状态、声音控制全废）。
    /// 所以这里逐个字段 `decodeIfPresent`，缺的用默认值。
    ///
    /// （放在扩展里是为了保留自动生成的成员初始化器 `ProbeAckPayload()`）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connected = try c.decodeIfPresent(Bool.self, forKey: .connected) ?? false
        device = try c.decodeIfPresent(String.self, forKey: .device) ?? ""
        live = try c.decodeIfPresent(Bool.self, forKey: .live) ?? false
        ip = try c.decodeIfPresent(String.self, forKey: .ip) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        computerMuted = try c.decodeIfPresent(Bool.self, forKey: .computerMuted) ?? false
        computerVolume = try c.decodeIfPresent(Double.self, forKey: .computerVolume) ?? 1
        latencyMs = try c.decodeIfPresent(Double.self, forKey: .latencyMs) ?? 0
        broadcasting = try c.decodeIfPresent(Bool.self, forKey: .broadcasting)
    }
}
