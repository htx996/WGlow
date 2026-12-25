import Foundation

public struct HyperionComponentState: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let enabled: Bool
    public var id: String { name }

    public var displayName: String {
        switch name {
        case "ALL": return "总开关 (ALL)"
        case "LEDDEVICE": return "LED 设备 (LEDDEVICE)"
        case "SMOOTHING": return "平滑过渡 (SMOOTHING)"
        case "BLACKBORDER": return "黑边检测 (BLACKBORDER)"
        case "GRABBER": return "内置抓屏 (GRABBER)"
        case "V4L": return "视频采集 (V4L)"
        case "EFFECTENGINE": return "特效引擎 (EFFECTENGINE)"
        case "FORWARDER": return "网络转发 (FORWARDER)"
        case "BOBLIGHTSERVER": return "Boblight 服务"
        default: return name
        }
    }
}

public struct HyperionAdjustment: Codable, Equatable, Sendable {
    public var brightness: Int
    public var gammaRed: Double
    public var gammaGreen: Double
    public var gammaBlue: Double
    public var saturationGain: Double

    public init(
        brightness: Int = 100,
        gammaRed: Double = 1.5,
        gammaGreen: Double = 1.5,
        gammaBlue: Double = 1.5,
        saturationGain: Double = 1.0
    ) {
        self.brightness = brightness
        self.gammaRed = gammaRed
        self.gammaGreen = gammaGreen
        self.gammaBlue = gammaBlue
        self.saturationGain = saturationGain
    }
}

public struct HyperionInstanceInfo: Codable, Equatable, Identifiable, Sendable {
    public let instance: Int
    public let friendlyName: String
    public let running: Bool
    public var id: Int { instance }

    enum CodingKeys: String, CodingKey {
        case instance
        case friendlyName = "friendly_name"
        case running
    }
}

public struct HyperionEffectInfo: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public var id: String { name }
}

public struct HyperionServerInfo: Equatable, Sendable {
    public let version: String?
    public let hostname: String?
    public let components: [HyperionComponentState]
    public let instances: [HyperionInstanceInfo]
    public let effects: [HyperionEffectInfo]
    public let adjustment: HyperionAdjustment?
}

public enum HyperionJSONRPCError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case apiError(String)
    case decodingError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL: return "Hyperion JSON-RPC 地址无效"
        case .httpError(let code): return "HTTP 错误: \(code)"
        case .apiError(let msg): return "Hyperion API 错误: \(msg)"
        case .decodingError(let msg): return "响应解析失败: \(msg)"
        }
    }
}

/// Hyperion.ng JSON-RPC 客户端（默认 http://<host>:8090/json-rpc）。
public final class HyperionJSONRPCClient: @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 5.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        self.session = URLSession(configuration: cfg)
    }

    public func sendCommand(
        _ payload: [String: Any],
        config: HyperionServerConfig
    ) async throws -> [String: Any] {
        guard let url = config.jsonRPCURL else {
            throw HyperionJSONRPCError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.authToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue("token \(config.authToken.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HyperionJSONRPCError.httpError(-1)
        }
        guard (200...299).contains(http.statusCode) else {
            throw HyperionJSONRPCError.httpError(http.statusCode)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HyperionJSONRPCError.decodingError("非 JSON 对象")
        }
        if let success = json["success"] as? Bool, !success {
            let errMsg = (json["error"] as? String) ?? "未知错误"
            throw HyperionJSONRPCError.apiError(errMsg)
        }
        return json
    }

    public func fetchServerInfo(config: HyperionServerConfig) async throws -> HyperionServerInfo {
        let json = try await sendCommand(["command": "serverinfo"], config: config)
        guard let info = json["info"] as? [String: Any] else {
            throw HyperionJSONRPCError.decodingError("缺少 info 字段")
        }

        let components = Self.parseComponents(from: info)
        let instances = Self.parseInstances(from: info)
        let effects = Self.parseEffects(from: info)
        let adjustment = Self.parseAdjustment(from: info)
        let hostname = info["hostname"] as? String
        let hyperionVersion = (info["hyperion"] as? [String: Any])?["version"] as? String

        return HyperionServerInfo(
            version: hyperionVersion,
            hostname: hostname,
            components: components,
            instances: instances,
            effects: effects,
            adjustment: adjustment
        )
    }

    public func setComponentState(component: String, enabled: Bool, config: HyperionServerConfig) async throws {
        _ = try await sendCommand([
            "command": "componentstate",
            "componentstate": [
                "component": component,
                "state": enabled
            ]
        ], config: config)
    }

    public func setAdjustment(_ adj: HyperionAdjustment, config: HyperionServerConfig) async throws {
        _ = try await sendCommand([
            "command": "adjustment",
            "adjustment": [
                "brightness": max(0, min(100, adj.brightness)),
                "gammaRed": adj.gammaRed,
                "gammaGreen": adj.gammaGreen,
                "gammaBlue": adj.gammaBlue,
                "saturationGain": adj.saturationGain
            ]
        ], config: config)
    }

    public func clearPriority(_ priority: Int32, config: HyperionServerConfig) async throws {
        _ = try await sendCommand([
            "command": "clear",
            "priority": Int(priority)
        ], config: config)
    }

    public func setColor(r: Int, g: Int, b: Int, priority: Int32, duration: Int = -1, config: HyperionServerConfig) async throws {
        _ = try await sendCommand([
            "command": "color",
            "color": [r, g, b],
            "priority": Int(priority),
            "duration": duration,
            "origin": config.origin
        ], config: config)
    }

    public func runEffect(name: String, priority: Int32, duration: Int = -1, config: HyperionServerConfig) async throws {
        _ = try await sendCommand([
            "command": "effect",
            "effect": ["name": name],
            "priority": Int(priority),
            "duration": duration,
            "origin": config.origin
        ], config: config)
    }

    public func switchInstance(instanceID: Int, config: HyperionServerConfig) async throws {
        _ = try await sendCommand([
            "command": "instance",
            "subcommand": "switchTo",
            "instance": instanceID
        ], config: config)
    }

    // MARK: - Parsers (exposed internally for unit tests)

    static func parseComponents(from info: [String: Any]) -> [HyperionComponentState] {
        guard let arr = info["components"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let name = item["name"] as? String,
                  let enabled = item["enabled"] as? Bool else { return nil }
            return HyperionComponentState(name: name, enabled: enabled)
        }
    }

    static func parseInstances(from info: [String: Any]) -> [HyperionInstanceInfo] {
        guard let arr = info["instance"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let instance = (item["instance"] as? NSNumber)?.intValue,
                  let friendlyName = item["friendly_name"] as? String,
                  let running = item["running"] as? Bool else { return nil }
            return HyperionInstanceInfo(instance: instance, friendlyName: friendlyName, running: running)
        }
    }

    static func parseEffects(from info: [String: Any]) -> [HyperionEffectInfo] {
        guard let arr = info["effects"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            return HyperionEffectInfo(name: name)
        }
    }

    static func parseAdjustment(from info: [String: Any]) -> HyperionAdjustment? {
        guard let arr = info["adjustment"] as? [[String: Any]], let first = arr.first else {
            return nil
        }
        return HyperionAdjustment(
            brightness: (first["brightness"] as? NSNumber)?.intValue ?? 100,
            gammaRed: (first["gammaRed"] as? NSNumber)?.doubleValue ?? 1.5,
            gammaGreen: (first["gammaGreen"] as? NSNumber)?.doubleValue ?? 1.5,
            gammaBlue: (first["gammaBlue"] as? NSNumber)?.doubleValue ?? 1.5,
            saturationGain: (first["saturationGain"] as? NSNumber)?.doubleValue ?? 1.0
        )
    }
}
