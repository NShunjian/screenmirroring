import Foundation

/// 本机网络信息：获取局域网 IPv4 地址与主机名
enum NetworkInfo {
    static var hostName: String {
        ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
    }

    /// 局域网 IPv4 地址，按 en0（Wi-Fi）优先排序
    static func lanIPv4Addresses() -> [String] {
        var result: [(name: String, address: String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr else { continue }
            guard addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: ifa.ifa_name)
            guard name != "lo0" else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(addr.pointee.sa_len)
            guard getnameinfo(addr, len, &host, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            guard ip != "127.0.0.1" else { continue }
            result.append((name, ip))
        }

        result.sort { lhs, rhs in
            let priority: [String] = ["en0", "en1", "en2", "en3"]
            let l = priority.firstIndex(of: lhs.name) ?? 99
            let r = priority.firstIndex(of: rhs.name) ?? 99
            return l == r ? lhs.name < rhs.name : l < r
        }
        return result.map { $0.address }
    }

    /// 首选地址（通常是 en0）
    static var primaryAddress: String? {
        lanIPv4Addresses().first
    }
}
