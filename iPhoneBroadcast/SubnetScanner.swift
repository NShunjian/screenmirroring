import Foundation

// ============================================================================
//  本地网段扫描
// ============================================================================

/// 本地网段扫描器
///
/// 背景：广播扩展跑在 App 扩展沙盒里，用 Bonjour（组播）找接收端会被系统拒绝，
/// DNS-SD 浏览直接返回 `kDNSServiceErr_NoAuth(-65555)`。
/// 根因是扩展要用组播必须带 `com.apple.developer.networking.multicast` 权限，
/// 而这个权限免费 Apple ID 账号拿不到（描述文件不会包含，Xcode 也无法自动开通）。
///
/// 方案：退回到最朴素的单播 TCP 探测——扫本机所在网段的投屏端口，
/// 第一个能连上的就是接收端。只用普通 socket，不依赖任何特权权限。
enum SubnetScanner {

    /// 本机的 IPv4 地址与子网掩码
    private struct InterfaceInfo {
        let address: UInt32
        let mask: UInt32
    }

    /// 单次探测的超时（毫秒）
    ///
    /// 之前是 300ms：整网 254 个地址按 8 路并发扫要 13 秒以上，用户抱怨「要等十几秒」。
    /// 降到 150ms 并提高并发后，同样扫完只要 1～2 秒。
    private static let probeTimeoutMs: Int32 = 150

    /// 一次扫描最多探测多少个地址（防止 /16 的大网段把电量和时间耗光）
    private static let maxProbes = 512

    /// 每批并发探测多少个地址
    ///
    /// `DispatchQueue.concurrentPerform` 的并发度等于 CPU 核心数（这台机器是 8），
    /// 对 254 个地址来说还是太慢。改成自己分批，每批 32 个地址同时探测，
    /// 命中就能立刻停下后面的批次。
    private static let batchSize = 32

    /// 缓存上次成功连上的接收端地址的文件名（存在扩展自己的沙盒里）
    private static let cacheFileName = "receiver.txt"

    /// 上次成功连上的接收端地址
    ///
    /// 电脑端重启后 IP 通常不变，用它直连可以跳过整个扫描过程（毫秒级）。
    static func cachedHost() -> String? {
        guard let url = cacheFileURL() else { return nil }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? nil : host
    }

    /// 记住这次连上的接收端地址，下次直接用它
    static func remember(host: String) {
        guard let url = cacheFileURL() else { return }
        try? host.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func cacheFileURL() -> URL? {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return dir.appendingPathComponent(cacheFileName)
    }

    /// 扫描本机网段，找出第一个能连上 `port` 的主机
    /// - Parameters:
    ///   - port: 投屏端口
    ///   - preferred: 优先尝试的主机（例如上次连成功的那个）
    /// - Returns: 形如 `192.168.x.x` 的地址；没找到返回 nil
    static func findReceiver(port: UInt16, preferred: [String] = []) -> String? {
        guard let info = localIPv4() else { return nil }
        var hosts = candidateHosts(info: info)
        guard !hosts.isEmpty else { return nil }

        // 上次连成功的地址排到最前面，命中就快
        if let first = preferred.first, let parsed = parse(first),
           let index = hosts.firstIndex(of: parsed) {
            hosts.remove(at: index)
            hosts.insert(parsed, at: 0)
        }

        var found: UInt32?
        let lock = NSLock()

        var index = 0
        while index < hosts.count {
            let upper = min(index + batchSize, hosts.count)
            let batch = hosts[index..<upper]
            let group = DispatchGroup()
            for host in batch {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    guard SubnetScanner.probe(host: host, port: port) else { return }
                    lock.lock()
                    if found == nil { found = host }
                    lock.unlock()
                }
            }
            group.wait()
            // 命中了就停掉后面的批次
            if found != nil { break }
            index = upper
        }

        guard let hit = found else { return nil }
        return string(hit)
    }

    // MARK: - 网络信息

    /// 取本机第一个 IPv4 接口（优先 en0，也就是 Wi-Fi）
    private static func localIPv4() -> InterfaceInfo? {
        var address: UInt32?
        var mask: UInt32?

        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }

        for cursor in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let iface = cursor.pointee
            guard let rawAddress = iface.ifa_addr,
                  let rawMask = iface.ifa_netmask else { continue }
            guard rawAddress.pointee.sa_family == UInt8(AF_INET) else { continue }

            // sockaddr 转型成 sockaddr_in 才能取地址与掩码
            let addressIn = withUnsafePointer(to: rawAddress.pointee) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            let maskIn = withUnsafePointer(to: rawMask.pointee) { pointer in
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }

            let ip = UInt32(bigEndian: addressIn.sin_addr.s_addr)
            let netmask = UInt32(bigEndian: maskIn.sin_addr.s_addr)

            // 优先 en0（Wi-Fi），其它接口作为备选
            let name = String(cString: iface.ifa_name)
            if name == "en0" {
                return InterfaceInfo(address: ip, mask: netmask)
            }
            if address == nil {
                address = ip
                mask = netmask
            }
        }

        guard let address, let mask else { return nil }
        return InterfaceInfo(address: address, mask: mask)
    }

    /// 根据地址与掩码算出要探测的主机列表
    private static func candidateHosts(info: InterfaceInfo) -> [UInt32] {
        let network = info.address & info.mask
        let broadcast = network | ~info.mask
        let total = broadcast > network ? Int(broadcast - network) : 0

        // 网段太大（例如 /16）时，退回按 /24 处理：家用网络绝大多数是 /24
        var low = network
        var high = broadcast
        if total > maxProbes {
            low = info.address & 0xFFFF_FF00
            high = low | 0x0000_00FF
        }

        var hosts: [UInt32] = []
        hosts.reserveCapacity(Int(high - low))
        for candidate in (low + 1)..<high {
            hosts.append(candidate)
            if hosts.count >= maxProbes { break }
        }
        return hosts
    }

    // MARK: - 单播探测

    /// 用非阻塞 socket 探测某个地址的端口是否开放
    private static func probe(host: UInt32, port: UInt16) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = host.bigEndian

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var result: Int32 = -1
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                result = connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, probeTimeoutMs) > 0 else { return false }

        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        withUnsafeMutablePointer(to: &socketError) { errorPointer in
            withUnsafeMutablePointer(to: &length) { lengthPointer in
                _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, errorPointer, lengthPointer)
            }
        }
        return socketError == 0
    }

    /// 把主机序的 IPv4 转成点分十进制
    private static func string(_ host: UInt32) -> String {
        "\((host >> 24) & 0xFF).\((host >> 16) & 0xFF).\((host >> 8) & 0xFF).\(host & 0xFF)"
    }

    /// 把点分十进制转成主机序的 IPv4
    private static func parse(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let byte = UInt32(part), byte <= 255 else { return nil }
            value = (value << 8) | byte
        }
        return value
    }
}
