import Foundation

// ============================================================================
//  扩展侧文件日志
// ============================================================================

/// 广播扩展的文件日志
///
/// 广播扩展是系统单独拉起的进程，`devicectl --console` 只能跟主 App，
/// 抓不到扩展的 stdout。为了能离线排查扩展内部状态（尤其是「扫不到接收端」
/// 还是「连不上」），把关键状态写进扩展自己的沙盒 Documents/broadcast.log，
/// 用下面的命令就能把日志取回本机：
///
/// ```bash
/// xcrun devicectl device copy from --device <设备ID> \
///   --domain-type appDataContainer \
///   --domain-identifier com.screenmirroring.phone.broadcast \
///   --source Documents/broadcast.log --destination /tmp/broadcast.log
/// ```
enum BroadcastLog {

    private static let fileName = "broadcast.log"

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// 日志文件路径（扩展自己的 Documents 目录）
    static var fileURL: URL? {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        return documents?.appendingPathComponent(fileName)
    }

    /// 写一行日志
    static func write(_ message: String) {
        NSLog("[投屏广播] %@", message)

        guard let url = fileURL else { return }
        let line = formatter.string(from: Date()) + " " + message + "\n"
        let data = Data(line.utf8)

        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
