import Foundation
import Darwin

enum WLEDRecoveryError: LocalizedError {
    case busy, identity, active, incomplete

    var errorDescription: String? {
        switch self {
        case .busy: return "另一个 WGlow 正在管理灯带。"
        case .identity: return "设备身份缺失或已更换，未写入状态。"
        case .active: return "设备仍在接收实时信号，请在信号停止后重试。"
        case .incomplete: return "无法确认 WLED 同步参数已恢复。"
        }
    }
}

/// Only persist the HTTP endpoint and fields required for recovery. The layout
/// and capture preferences may change independently between launches.
struct WLEDRecoveryRecord: Codable, Equatable, Sendable {
    var host: String
    var port: UInt16
    let original: WLEDRealtimeState
    var usedEffect = false

    init(server: WLEDServerConfig, original: WLEDRealtimeState) {
        host = server.host
        port = server.httpPort
        self.original = original
    }

    var server: WLEDServerConfig { WLEDServerConfig(host: host, httpPort: port) }

    func matches(_ other: WLEDServerConfig) -> Bool {
        port == other.httpPort && host.caseInsensitiveCompare(other.host) == .orderedSame
    }

    func verifyIdentity(_ current: WLEDRealtimeState, requireID: Bool) throws {
        if (requireID && original.deviceID == nil) || original.deviceID != current.deviceID {
            throw WLEDRecoveryError.identity
        }
    }

    func verifySource(_ current: WLEDRealtimeState, allowDDP: Bool, localIP: String?) throws {
        if current.wasLive {
            guard allowDDP, current.liveMode?.uppercased() == "DDP" else {
                throw WLEDRecoveryError.active
            }
            if let ip = current.liveSourceIP, !ip.isEmpty, ip != "0.0.0.0", ip != localIP {
                // NWPath sometimes omits the bound IPv4 address for a UDP flow.
                if localIP == nil && Self.isLocalAddress(ip) { return }
                throw WLEDRecoveryError.active
            }
        }
    }

    private static func isLocalAddress(_ ip: String) -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return false }
        defer { freeifaddrs(head) }
        var next = list
        while let entry = next {
            next = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count),
                           nil, 0, NI_NUMERICHOST) == 0 && String(cString: name) == ip { return true }
        }
        return false
    }

    func interruption(_ current: WLEDRealtimeState, localIP: String?) -> String? {
        do {
            try verifyIdentity(current, requireID: false)
            try verifySource(current, allowDDP: true, localIP: localIP)
        } catch { return error.localizedDescription }
        if !current.isOn { return "设备已关灯，屏幕同步已暂停。" }
        if (current.liveOverride ?? 0) != 0 { return "设备已切换到本地控制，屏幕同步已暂停。" }
        return nil
    }

    /// A current session can release its own DDP. An old journal can never
    /// terminate live input, replay a power decision or write a scene.
    func restoration(current: WLEDRealtimeState, power: WLEDReleasePower? = nil,
                     localIP: String? = nil) throws -> [String: Any] {
        try verifyIdentity(current, requireID: power == nil)
        try verifySource(current, allowDDP: power != nil, localIP: localIP)
        var result: [String: Any] = [:]
        if let power {
            result["live"] = false
            result["on"] = power.finalPower(previous: original.isOn)
            if power == .turnOff { result["tt"] = 0 }
        }
        if let prior = original.liveOverride {
            guard let lor = current.liveOverride else { throw WLEDRecoveryError.incomplete }
            if lor != prior && (lor == 0 || (usedEffect && lor == 2)) { result["lor"] = prior }
        }
        if let prior = original.udpSync {
            guard let now = current.udpSync else { throw WLEDRecoveryError.incomplete }
            var udp: [String: Any] = [:]
            if prior.send && !now.send { udp["send"] = true }
            if let mask = prior.receiveGroups {
                guard let groups = now.receiveGroups else { throw WLEDRecoveryError.incomplete }
                if groups == 0 && mask != 0 { udp["rgrp"] = Int(mask) }
            } else if prior.recv && !now.recv && now.receiveGroups == nil {
                udp["recv"] = true
            }
            if !udp.isEmpty {
                udp["nn"] = true
                result["udpn"] = udp
            }
        }
        return result
    }

    func recover(read: () async throws -> WLEDRealtimeState,
                 write: ([String: Any]) async throws -> Void) async throws {
        let payload = try restoration(current: try await read())
        guard !payload.isEmpty else { return }
        try await write(payload)
        guard try restoration(current: try await read()).isEmpty else { throw WLEDRecoveryError.incomplete }
    }
}

/// The lock is separate from the atomically replaced JSON file. A second app
/// instance must never interpret an active session as an interrupted one.
final class WLEDRecoveryStore {
    private let lock: FileHandle
    private let url: URL
    private(set) var records: [UUID: WLEDRecoveryRecord]

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "WGlow/Recovery")) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appending(path: "session.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw WLEDRecoveryError.busy }
        url = directory.appending(path: "devices.json")
        do {
            records = try JSONDecoder().decode([UUID: WLEDRecoveryRecord].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            records = [:]
        }
    }

    func save(_ value: WLEDRecoveryRecord?, for id: UUID) throws {
        var next = records
        next[id] = value
        try JSONEncoder().encode(next).write(to: url, options: .atomic)
        records = next
    }
}
