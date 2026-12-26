import Foundation
import Network
import Darwin

public struct WLEDDiscoveredDevice: Identifiable, Equatable, Sendable {
    public let host: String
    public let name: String
    public let version: String
    public let ledCount: Int
    public let httpPort: UInt16
    public let ddpPort: UInt16
    public let mac: String?

    public var id: String { "\(host):\(httpPort)" }

    public init(
        host: String,
        name: String,
        version: String = "-",
        ledCount: Int = 0,
        httpPort: UInt16 = 80,
        ddpPort: UInt16 = 4048,
        mac: String? = nil
    ) {
        self.host = host
        self.name = name
        self.version = version
        self.ledCount = ledCount
        self.httpPort = httpPort
        self.ddpPort = ddpPort
        self.mac = mac
    }
}

/// 局域网 WLED 设备发现服务：
/// 1. Bonjour/mDNS (`_wled._tcp`) 快速发现
/// 2. 活跃 IPv4 `/24` 子网并发 HTTP `/json/info` 探测兜底（兼容关闭/拦截 mDNS 的路由器）
public enum WLEDDiscoveryService {
    /// 解析 WLED `/json/info`（或完整 `/json`）响应，过滤掉非 WLED 的路由器/普通网页服务。
    public static func parseInfoResponse(
        data: Data,
        fallbackHost: String,
        httpPort: UInt16 = 80
    ) -> WLEDDiscoveredDevice? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let info = (root["info"] as? [String: Any]) ?? root
        let brand = (info["brand"] as? String)?.lowercased()
        let leds = info["leds"] as? [String: Any]
        let ledCount = (leds?["count"] as? NSNumber)?.intValue ?? 0
        let version = (info["ver"] as? String) ?? ""
        let hasUDPPort = info["udpport"] != nil
        let hasArch = info["arch"] is String

        let isWLED = (brand == "wled") || (!version.isEmpty && leds != nil && (hasUDPPort || hasArch))
        guard isWLED else { return nil }

        let reportedIP = (info["ip"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host = (!reportedIP.isEmpty && reportedIP != "0.0.0.0") ? reportedIP : fallbackHost
        let name = ((info["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "WLED"
        let mac = info["mac"] as? String

        return WLEDDiscoveredDevice(
            host: host,
            name: name,
            version: version.isEmpty ? "-" : version,
            ledCount: ledCount,
            httpPort: httpPort,
            ddpPort: 4048,
            mac: mac
        )
    }

    /// 枚举本机活跃的非回环 IPv4 `/24` 网段前缀（如 `["192.168.2"]`），优先 `en*` 物理/Wi-Fi 网卡。
    public static func localIPv4Subnets(maxSubnets: Int = 2) -> [String] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return [] }
        defer { freeifaddrs(ifaddrPtr) }

        var preferred: [String] = []
        var others: [String] = []
        var seen = Set<String>()

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuf,
                socklen_t(hostBuf.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard rc == 0 else { continue }
            let ip = String(cString: hostBuf)
            let parts = ip.split(separator: ".")
            guard parts.count == 4 else { continue }
            if parts[0] == "169" && parts[1] == "254" { continue } // 跳过 link-local

            let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
            guard seen.insert(prefix).inserted else { continue }

            let name = String(cString: current.pointee.ifa_name)
            if name.hasPrefix("en") {
                preferred.append(prefix)
            } else {
                others.append(prefix)
            }
        }

        return Array((preferred + others).prefix(max(1, maxSubnets)))
    }

    /// 按自然数值顺序比较两个 IPv4 地址，便于扫描列表排序。
    public static func compareHosts(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        if pa.count == 4 && pb.count == 4 {
            for i in 0..<4 where pa[i] != pb[i] {
                return pa[i] < pb[i]
            }
            return false
        }
        return a.localizedStandardCompare(b) == .orderedAscending
    }

    private static func makeProbeSession(timeout: TimeInterval) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 1.5
        cfg.waitsForConnectivity = false
        cfg.connectionProxyDictionary = [:] // 绕过系统代理直连局域网
        return URLSession(configuration: cfg)
    }

    /// 向指定主机发起 `/json/info` 探测。
    public static func probeHost(
        host: String,
        httpPort: UInt16 = 80,
        timeout: TimeInterval = 1.0
    ) async -> WLEDDiscoveredDevice? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: "http://\(trimmed):\(httpPort)/json/info") else {
            return nil
        }
        let session = makeProbeSession(timeout: timeout)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return parseInfoResponse(data: data, fallbackHost: trimmed, httpPort: httpPort)
        } catch {
            return nil
        }
    }

    /// 并行执行 mDNS (`_wled._tcp`) 浏览 + 本机 IPv4 `/24` 网段扫描，发现即回调。
    public static func discover(
        onDeviceFound: @escaping @Sendable (WLEDDiscoveredDevice) -> Void
    ) async {
        let collector = DiscoveryDeduplicator(onFound: onDeviceFound)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await browseBonjour(collector: collector, duration: 2.8)
            }

            let subnets = localIPv4Subnets(maxSubnets: 2)
            let targets = subnets.flatMap { prefix in
                (1...254).map { "\(prefix).\($0)" }
            }
            if !targets.isEmpty {
                group.addTask {
                    let session = makeProbeSession(timeout: 0.85)
                    defer { session.finishTasksAndInvalidate() }
                    let concurrency = 32
                    await withTaskGroup(of: Void.self) { sweep in
                        var iter = targets.makeIterator()
                        for _ in 0..<min(concurrency, targets.count) {
                            if let host = iter.next() {
                                sweep.addTask {
                                    await probeWithSharedSession(host: host, session: session, collector: collector)
                                }
                            }
                        }
                        while await sweep.next() != nil {
                            if Task.isCancelled { break }
                            if let nextHost = iter.next() {
                                sweep.addTask {
                                    await probeWithSharedSession(host: nextHost, session: session, collector: collector)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func probeWithSharedSession(
        host: String,
        session: URLSession,
        collector: DiscoveryDeduplicator
    ) async {
        guard !Task.isCancelled,
              let url = URL(string: "http://\(host):80/json/info") else { return }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let device = parseInfoResponse(data: data, fallbackHost: host, httpPort: 80) else {
                return
            }
            await collector.record(device)
        } catch {
            // 扫描过程中绝大多数地址无响应，忽略即可
        }
    }

    static func rediscover(_ mac: String) async -> WLEDDiscoveredDevice? {
        let collector = DiscoveryDeduplicator(onFound: { _ in })
        await browseBonjour(collector: collector, duration: 2.5)
        return await collector.match(mac)
    }

    private static func browseBonjour(collector: DiscoveryDeduplicator, duration: TimeInterval) async {
        let queue = DispatchQueue(label: "com.hyperionswift.wled.bonjour")
        let browser = NWBrowser(for: .bonjour(type: "_wled._tcp", domain: nil), using: .tcp)
        let box = BonjourResolverBox()

        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint else { continue }
                guard box.markSeen(result.endpoint) else { continue }
                let conn = NWConnection(to: result.endpoint, using: .tcp)
                box.track(conn)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        var resolvedHost: String?
                        var resolvedPort: UInt16 = 80
                        if case .hostPort(let host, let port)? = conn.currentPath?.remoteEndpoint {
                            resolvedPort = port.rawValue
                            switch host {
                            case .ipv4(let addr):
                                let raw = "\(addr)"
                                resolvedHost = raw.split(separator: "%").first.map(String.init)
                            case .name(let hostname, _):
                                resolvedHost = hostname
                            default:
                                break
                            }
                        }
                        conn.cancel()
                        box.untrack(conn)
                        if let ip = resolvedHost {
                            Task {
                                if let info = await probeHost(host: ip, httpPort: resolvedPort, timeout: 1.2) {
                                    await collector.record(info)
                                } else {
                                    await collector.record(WLEDDiscoveredDevice(host: ip, name: name, httpPort: resolvedPort))
                                }
                            }
                        }
                    case .failed, .cancelled:
                        box.untrack(conn)
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        }

        browser.start(queue: queue)
        await withTaskCancellationHandler {
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        } onCancel: {
            browser.cancel()
            box.cancelAll()
        }
        browser.cancel()
        box.cancelAll()
    }
}

private actor DiscoveryDeduplicator {
    private var devicesByHost: [String: WLEDDiscoveredDevice] = [:]
    private let onFound: @Sendable (WLEDDiscoveredDevice) -> Void

    init(onFound: @escaping @Sendable (WLEDDiscoveredDevice) -> Void) {
        self.onFound = onFound
    }

    func match(_ mac: String) -> WLEDDiscoveredDevice? {
        devicesByHost.values.first { $0.mac?.lowercased().filter { $0.isHexDigit } == mac }
    }

    func record(_ device: WLEDDiscoveredDevice) {
        if let existing = devicesByHost[device.host] {
            // 若已有带完整固件/灯珠信息的记录，不降级覆盖
            if existing.ledCount > 0 && device.ledCount == 0 {
                return
            }
            if existing == device {
                return
            }
        }
        devicesByHost[device.host] = device
        onFound(device)
    }
}

private final class BonjourResolverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = Set<NWEndpoint>()
    private var active: [ObjectIdentifier: NWConnection] = [:]

    func markSeen(_ endpoint: NWEndpoint) -> Bool {
        lock.withLock {
            seen.insert(endpoint).inserted
        }
    }

    func track(_ conn: NWConnection) {
        lock.withLock {
            active[ObjectIdentifier(conn)] = conn
        }
    }

    func untrack(_ conn: NWConnection) {
        _ = lock.withLock {
            active.removeValue(forKey: ObjectIdentifier(conn))
        }
    }

    func cancelAll() {
        let conns = lock.withLock { () -> [NWConnection] in
            let list = Array(active.values)
            active.removeAll()
            return list
        }
        for c in conns {
            c.cancel()
        }
    }
}
