import Foundation

public struct WLEDUDPSyncState: Equatable, Sendable, Codable {
    public let send: Bool
    public let recv: Bool

    public let receiveGroups: UInt8?

    var payload: [String: Any] {
        var fields: [String: Any] = ["send": send, "recv": recv]
        if let receiveGroups { fields["rgrp"] = Int(receiveGroups) }
        return fields
    }

    public init(send: Bool, recv: Bool, receiveGroups: UInt8? = nil) {
        self.receiveGroups = receiveGroups
        self.send = send
        self.recv = recv
    }
}

/// 原始接管状态；仅恢复 WGlow 改动的字段，不覆盖其他设备设置。
public struct WLEDRealtimeState: Equatable, Sendable, Codable {
    public let isOn: Bool
    public let liveOverride: Int?
    public let udpSync: WLEDUDPSyncState?
    public let wasLive: Bool
    public let liveMode: String?
    public let liveSourceIP: String?
    public let deviceID: String?
    public var segments: [WLEDSegment]?
    public var uptime: Int?
    public var brightness: Int?
    public var preset: Int?
    public var rgbw: Bool?

    public init(isOn: Bool, liveOverride: Int?, udpSync: WLEDUDPSyncState?, wasLive: Bool,
                liveMode: String? = nil, liveSourceIP: String? = nil, deviceID: String? = nil) {
        let mac = deviceID?.lowercased().filter { $0 != ":" && $0 != "-" } ?? ""
        self.deviceID = mac.count == 12 && mac.allSatisfy(\.isHexDigit) && mac != "000000000000" ? mac : nil
        self.isOn = isOn
        self.liveOverride = liveOverride
        self.udpSync = udpSync
        self.wasLive = wasLive
        self.liveMode = liveMode
        self.liveSourceIP = liveSourceIP
    }
}

struct DDPFirstFrameEvidence: Equatable, Sendable {
    let localSourceIP: String?
    private let token = UUID()

    init(localSourceIP: String?) { self.localSourceIP = localSourceIP }
}

public struct WLEDDeviceInfo: Equatable, Sendable {
    public let name: String
    public let version: String
    public let ledCount: Int
    public var isOn: Bool
    public var brightness: Int // 0..255
    public var currentEffectID: Int
    public var isLiveActive: Bool
    public internal(set) var liveSource: String?
    public let udpSync: WLEDUDPSyncState?
    public let effects: [WLEDEffectItem]
    public var segments: [WLEDSegment] = []
    public var rgbw: Bool = false

    public init(
        name: String,
        version: String,
        ledCount: Int,
        isOn: Bool,
        brightness: Int,
        currentEffectID: Int,
        isLiveActive: Bool,
        liveSource: String?,
        udpSync: WLEDUDPSyncState? = nil,
        effects: [WLEDEffectItem]
    ) {
        self.name = name
        self.version = version
        self.ledCount = ledCount
        self.isOn = isOn
        self.brightness = brightness
        self.currentEffectID = currentEffectID
        self.isLiveActive = isLiveActive
        self.liveSource = liveSource
        self.udpSync = udpSync
        self.effects = effects
    }
}

extension WLEDServerConfig {
    // Keep the shortcut indicator and the JSON command on the same RGBW conversion.
    func solidChannels(r: Int, g: Int, b: Int) -> [Int] {
        guard rgbw == true else { return [r, g, b] }
        let white = Int((Double(min(r, g, b)) * (whiteMix ?? 1)).rounded())
        let gain = min(255, Int((Double(white) * (whiteGain ?? 1)).rounded()))
        return [r - white, g - white, b - white, gain]
    }
}

public struct WLEDSelection {
    public let effect: Int
    private let colors: [[Int]?]
    private let config: WLEDServerConfig

    public init?(info: WLEDDeviceInfo, config: WLEDServerConfig) {
        guard info.isOn, !info.isLiveActive else { return nil }
        let ids = config.targetSegments
        let targets = ids.compactMap { id in info.segments.first { $0.id == id } }
        guard targets.count == ids.count, let first = targets.first,
              targets.allSatisfy({ $0.effect == first.effect && $0.isOn != false }) else { return nil }
        effect = first.effect
        colors = targets.map(\.color)
        self.config = config
    }

    public func matchesColor(r: Int, g: Int, b: Int) -> Bool {
        guard effect == 0 else { return false }
        let channels = config.solidChannels(r: r, g: g, b: b)
        // RGB firmware can include an unused fourth channel in its reply.
        return colors.allSatisfy { color in
            guard let color, (3...4).contains(color.count) else { return false }
            return color.prefix(3).elementsEqual(channels.prefix(3))
                && (color.count == 4 ? color[3] : 0) == (channels.count == 4 ? channels[3] : 0)
        }
    }
}

public struct WLEDEffectItem: Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name
    }
}

public extension Array where Element == WLEDEffectItem {
    func matchingEffects(_ query: String) -> [WLEDEffectItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return self }
        if text.hasPrefix("#"), let id = Int(text.dropFirst()) {
            return filter { $0.id == id }
        }
        let id = Int(text)
        return filter { $0.id == id || $0.name.localizedCaseInsensitiveContains(text) }
    }

    func page(containingEffect id: Int?, pageSize: Int) -> Int {
        guard pageSize > 0, let id, let index = firstIndex(where: { $0.id == id }) else { return 0 }
        return index / pageSize
    }
}

public enum WLEDJSONError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case decodingError(String)
    case alreadyLive
    case realtimeStillActive
    case ddpNotConfirmed
    case differentRealtimeSource
    case externalOff

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "WLED HTTP 地址无效"
        case .httpError(let code): return "WLED HTTP 错误: \(code)"
        case .decodingError(let msg): return "WLED 响应解析失败: \(msg)"
        case .alreadyLive: return "WLED 已处于实时模式，可能是上次同步残留。"
        case .realtimeStillActive: return "WLED 实时模式再次激活，请先停止其他实时信号源。"
        case .ddpNotConfirmed: return "未确认 WLED 已进入 DDP 实时模式，未发送开灯命令。请检查接收设置与网络。"
        case .externalOff: return "启动过程中设备被关闭，已让出控制。"
        case .differentRealtimeSource: return "WLED 正在接收其他实时信号，未发送开灯命令。"
        }
    }
}

/// WLED HTTP JSON API 客户端（/json, /json/state）。
/// 支持读取设备信息/灯珠数量、电源开关、亮度、切换内置特效、纯色控制与退出实时覆盖。
public final class WLEDJSONClient: @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 4.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        self.session = URLSession(configuration: cfg)
    }

    deinit { session.invalidateAndCancel() }

    func cancelPendingReads() {
        session.getAllTasks { tasks in
            for task in tasks where task.originalRequest?.httpMethod == "GET" { task.cancel() }
        }
    }

    public func fetchDeviceInfo(config: WLEDServerConfig) async throws -> WLEDDeviceInfo {
        guard let url = config.baseHTTPURL?.appendingPathComponent("json") else {
            throw WLEDJSONError.invalidURL
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw WLEDJSONError.httpError(code)
        }
        var result = try Self.parseDeviceInfo(data: data)
        if let id = config.segmentID, let segment = result.segments.first(where: { $0.id == id }) {
            result.currentEffectID = segment.effect
        }
        return result
    }

    /// 只读取接管需要的字段，避免在缺失状态时猜测并覆盖灯带。
    public func readRealtimeState(config: WLEDServerConfig, compact: Bool = false) async throws -> WLEDRealtimeState {
        guard let url = config.baseHTTPURL?.appendingPathComponent(compact ? "json/si" : "json") else { throw WLEDJSONError.invalidURL }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (data, response) = try await session.data(for: request)
        if compact, (response as? HTTPURLResponse)?.statusCode == 404 {
            return try await readRealtimeState(config: config)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw WLEDJSONError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let result = try Self.parseRealtimeState(data: data)
        if let expected = config.deviceID, result.deviceID != expected { throw WLEDRecoveryError.identity }
        return result
    }

    static func parseRealtimeState(data: Data) throws -> WLEDRealtimeState {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = root["state"] as? [String: Any], let on = state["on"] as? Bool,
              let info = root["info"] as? [String: Any], let live = info["live"] as? Bool else {
            throw WLEDJSONError.decodingError("缺少设备电源或实时状态")
        }
        let udpn = state["udpn"] as? [String: Any]
        let sync: WLEDUDPSyncState?
        if let send = udpn?["send"] as? Bool, let recv = udpn?["recv"] as? Bool {
            sync = WLEDUDPSyncState(send: send, recv: recv, receiveGroups: udpn?["rgrp"] as? UInt8)
        } else { sync = nil }
        var result = WLEDRealtimeState(isOn: on, liveOverride: (state["lor"] as? NSNumber)?.intValue,
                                 udpSync: sync, wasLive: live, liveMode: info["lm"] as? String,
                                 liveSourceIP: info["lip"] as? String, deviceID: info["mac"] as? String)
        let leds = info["leds"] as? [String: Any]
        result.segments = WLEDSegment.parse(state["seg"] as? [[String: Any]] ?? [])
        result.uptime = info["uptime"] as? Int
        result.brightness = state["bri"] as? Int
        result.preset = state["ps"] as? Int
        result.rgbw = supportsWhite(leds)
        return result
    }

    private static func supportsWhite(_ leds: [String: Any]?) -> Bool {
        if let rgbw = leds?["rgbw"] as? Bool { return rgbw }
        return ((leds?["lc"] as? Int ?? 0) & 2) != 0
    }

    /// 只有明确授权的目标才允许退出旧实时模式。清除后短暂观察，避免与持续发帧的控制器争抢。
    @MainActor
    static func prepareRealtimeSnapshot(
        allowTakeover: Bool,
        retryWakeTimeout: Bool = false,
        read: () async throws -> WLEDRealtimeState,
        clear: () async throws -> Void,
        wait: () async throws -> Void,
        checkCurrent: () throws -> Void
    ) async throws -> WLEDRealtimeState {
        let original: WLEDRealtimeState
        do {
            original = try await read()
        } catch let error as URLError where retryWakeTimeout && !allowTakeover && error.code == .timedOut {
            // The first GET already waited for the wake probe timeout. Retry only
            // this read once, before acquiring a lease or writing any state.
            try Task.checkCancellation()
            try checkCurrent()
            original = try await read()
        }
        try checkCurrent()
        guard original.wasLive else { return original }
        guard allowTakeover else { throw WLEDJSONError.alreadyLive }
        try await clear()
        try checkCurrent()
        try await wait()
        try checkCurrent()
        let afterClear = try await read()
        try checkCurrent()
        guard !afterClear.wasLive else { throw WLEDJSONError.realtimeStillActive }
        return afterClear
    }

    /// 仅清除实时模式，不修改设备电源、同步设置、亮度或预设。
    public static func clearRealtimeModePayload() -> [String: Any] { ["live": false] }

    @MainActor
    public func prepareRealtimeSnapshot(
        config: WLEDServerConfig,
        allowTakeover: Bool,
        retryWakeTimeout: Bool = false,
        checkCurrent: () throws -> Void
    ) async throws -> WLEDRealtimeState {
        try await Self.prepareRealtimeSnapshot(
            allowTakeover: allowTakeover,
            retryWakeTimeout: retryWakeTimeout,
            read: { try await self.readRealtimeState(config: config) },
            clear: { try await self.setState(Self.clearRealtimeModePayload(), config: config) },
            wait: { try await Task.sleep(nanoseconds: 750_000_000) },
            checkCurrent: checkCurrent
        )
    }

    public static func releaseLiveStreamPayload(original: WLEDRealtimeState, power: WLEDReleasePower = .restorePreviousPower) -> [String: Any] {
        var payload: [String: Any] = ["live": false, "on": power.finalPower(previous: original.isOn), "lor": original.liveOverride ?? 0]
        if power == .turnOff { payload["tt"] = 0 }
        if let sync = original.udpSync { payload["udpn"] = sync.payload }
        return payload
    }

    public func releaseLiveStream(original: WLEDRealtimeState, config: WLEDServerConfig, power: WLEDReleasePower = .restorePreviousPower) async throws {
        try await setState(Self.releaseLiveStreamPayload(original: original, power: power), config: config)
    }

    public func setState(_ payload: [String: Any], config: WLEDServerConfig) async throws {
        guard let url = config.baseHTTPURL?.appendingPathComponent("json/state") else {
            throw WLEDJSONError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw WLEDJSONError.httpError(code)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["success"] as? Bool == true, object["error"] == nil else {
            throw WLEDJSONError.decodingError("设备拒绝状态修改")
        }
    }

    public func setPower(on: Bool, restoreUDPSync: WLEDUDPSyncState? = nil, config: WLEDServerConfig) async throws {
        var payload: [String: Any] = ["on": on]
        if !on { payload["tt"] = 0 }
        if let udpn = restoreUDPSync {
            payload["udpn"] = udpn.payload
        }
        try await setState(payload, config: config)
    }

    public func setBrightness(_ brightness: Int, config: WLEDServerConfig) async throws {
        let clamped = max(1, min(255, brightness))
        try await setState(["on": true, "bri": clamped], config: config)
    }

    public func triggerEffect(effectID: Int, config: WLEDServerConfig, override: Bool = true) async throws {
        var payload: [String: Any] = [
            "on": true,
            "seg": config.targetSegments.map { ["id": $0, "fx": effectID] }
        ]
        if override { payload["lor"] = 2 }
        try await setState(payload, config: config)
    }

    public func setSolidColor(r: Int, g: Int, b: Int, config: WLEDServerConfig, override: Bool = true) async throws {
        let values = config.solidChannels(r: r, g: g, b: b)
        var payload: [String: Any] = [
            "on": true,
            "seg": config.targetSegments.map { ["id": $0, "fx": 0, "col": [values]] as [String: Any] }
        ]
        if override { payload["lor"] = 2 }
        try await setState(payload, config: config)
    }

    /// 准备 DDP 接收：既不提前开灯显示旧预设，也不发送无限期 live:true。
    public static func resumeLiveStreamPayload(disableUDPSync: Bool = true, disableGroups: Bool = false) -> [String: Any] {
        var payload: [String: Any] = ["lor": 0]
        if disableUDPSync {
            // 对齐 hyperion.ng：串流期间临时关闭 UDP 同步收发，避免与 Home Assistant / 其他 WLED 冲突抢占
            payload["udpn"] = WLEDUDPSyncState(send: false, recv: false, receiveGroups: disableGroups ? 0 : nil).payload
        }
        return payload
    }

    /// 恢复接受实时 DDP 流；由 DDP 帧触发实时模式和固件配置的超时。
    public func resumeLiveStream(config: WLEDServerConfig, disableUDPSync: Bool = true, disableGroups: Bool = false) async throws {
        try await setState(Self.resumeLiveStreamPayload(disableUDPSync: disableUDPSync, disableGroups: disableGroups), config: config)
    }

    /// Logical power-on is safe only after the device itself reports DDP active.
    static func confirmedDDPPowerPayload() -> [String: Any] { ["on": true, "tt": 0] }

    @MainActor
    static func confirmDDPAndEnablePower(
        attempts: Int = 16,
        allowPowerOn: Bool = true,
        sentFrame: () -> DDPFirstFrameEvidence?,
        read: () async throws -> WLEDRealtimeState,
        powerOn: () async throws -> Void,
        wait: () async throws -> Void,
        checkCurrent: () throws -> Void
    ) async throws {
        for attempt in 0..<max(0, attempts) {
            try checkCurrent()
            if let evidence = sentFrame() {
                let state = try await read()
                try checkCurrent()
                // A reconnect can invalidate the local-send evidence while a GET is in flight.
                if sentFrame() == evidence, state.wasLive {
                    if let mode = state.liveMode, !mode.isEmpty, mode.caseInsensitiveCompare("DDP") != .orderedSame {
                        throw WLEDJSONError.differentRealtimeSource
                    }
                    if state.liveMode?.caseInsensitiveCompare("DDP") == .orderedSame {
                        if let local = evidence.localSourceIP, let remote = state.liveSourceIP,
                           !remote.isEmpty, remote != "0.0.0.0",
                           local.caseInsensitiveCompare(remote) != .orderedSame {
                            throw WLEDJSONError.differentRealtimeSource
                        }
                        if (state.liveOverride ?? 0) == 0 {
                            try checkCurrent()
                            if !state.isOn {
                                guard allowPowerOn else { throw WLEDJSONError.externalOff }
                                try await powerOn()
                            }
                            try checkCurrent()
                            return
                        }
                    }
                }
            }
            if attempt + 1 < attempts { try await wait() }
        }
        throw WLEDJSONError.ddpNotConfirmed
    }

    // Subdivide only the first local wait. A missing frame costs the same 200 ms,
    // and unconfirmed remote state still uses the regular HTTP retry interval.
    @MainActor
    static func waitForFirstFrame(
        sentFrame: () -> DDPFirstFrameEvidence?,
        sleep: (UInt64) async throws -> Void
    ) async throws {
        for _ in 0..<8 {
            try await sleep(25_000_000)
            if sentFrame() != nil { return }
        }
    }

    @MainActor
    func confirmDDPAndEnablePower(
        config: WLEDServerConfig,
        allowPowerOn: Bool = true,
        sentFrame: () -> DDPFirstFrameEvidence?,
        checkCurrent: () throws -> Void
    ) async throws {
        var awaitingFirstFrame = true
        try await Self.confirmDDPAndEnablePower(
            allowPowerOn: allowPowerOn,
            sentFrame: sentFrame,
            read: {
                awaitingFirstFrame = false
                return try await self.readRealtimeState(config: config)
            },
            powerOn: { try await self.setState(Self.confirmedDDPPowerPayload(), config: config) },
            wait: {
                if awaitingFirstFrame {
                    awaitingFirstFrame = false
                    try await Self.waitForFirstFrame(sentFrame: sentFrame) {
                        try await Task.sleep(nanoseconds: $0)
                    }
                } else {
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
            },
            checkCurrent: checkCurrent
        )
    }

    // MARK: - Parser (exposed internally for unit tests)

    static func parseDeviceInfo(data: Data) throws -> WLEDDeviceInfo {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WLEDJSONError.decodingError("非 JSON 对象")
        }
        let state = root["state"] as? [String: Any] ?? [:]
        let info = root["info"] as? [String: Any] ?? [:]
        let leds = info["leds"] as? [String: Any] ?? [:]
        let segs = state["seg"] as? [[String: Any]] ?? []
        let effectNames = root["effects"] as? [String] ?? []

        let name = (info["name"] as? String) ?? "WLED"
        let version = (info["ver"] as? String) ?? "-"
        let ledCount = (leds["count"] as? NSNumber)?.intValue ?? 0
        let isOn = (state["on"] as? Bool) ?? false
        let brightness = (state["bri"] as? NSNumber)?.intValue ?? 128
        let currentEffectID = (segs.first?["fx"] as? NSNumber)?.intValue ?? 0
        let isLiveActive = (info["live"] as? Bool) ?? false
        let liveSource = info["lm"] as? String
        let udpSync: WLEDUDPSyncState?
        if let udpn = state["udpn"] as? [String: Any] {
            udpSync = WLEDUDPSyncState(
                send: (udpn["send"] as? Bool) ?? false,
                recv: (udpn["recv"] as? Bool) ?? false, receiveGroups: udpn["rgrp"] as? UInt8
            )
        } else {
            udpSync = nil
        }

        // WLED uses array offsets as protocol IDs. Filter only after indexing.
        let effects = effectNames.enumerated().compactMap { idx, label -> WLEDEffectItem? in
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.uppercased() != "RSVD" else { return nil }
            return WLEDEffectItem(id: idx, name: name)
        }

        var result = WLEDDeviceInfo(
            name: name,
            version: version,
            ledCount: ledCount,
            isOn: isOn,
            brightness: brightness,
            currentEffectID: currentEffectID,
            isLiveActive: isLiveActive,
            liveSource: liveSource,
            udpSync: udpSync,
            effects: effects
        )
        result.segments = WLEDSegment.parse(segs)
        result.rgbw = supportsWhite(leds)
        return result
    }
}

