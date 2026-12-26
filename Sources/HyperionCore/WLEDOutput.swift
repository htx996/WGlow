import Foundation

public struct WLEDSegment: Equatable, Codable, Sendable, Identifiable {
    public let id: Int
    public let start: Int
    public let stop: Int
    public let white: Bool?
    public let effect: Int
    public var length: Int { stop - start }

    static func parse(_ raw: [[String: Any]]) -> [Self] {
        raw.compactMap { value in
            guard let id = value["id"] as? Int, (0...255).contains(id),
                  let start = value["start"] as? Int, let stop = value["stop"] as? Int,
                  start >= 0, start < stop, stop <= 65535 else { return nil }
            return Self(id: id, start: start, stop: stop, white: (value["lc"] as? Int).map { $0 & 2 != 0 }, effect: value["fx"] as? Int ?? 0)
        }
    }
}

struct WLEDOutputRoute: Equatable, Sendable {
    var whiteMix: Double?
    var start = 0
    var length: Int?
    var channels: Int { whiteMix == nil ? 3 : 4 }
    var offset: Int { start * channels }

    enum Failure: LocalizedError {
        case segment, size(Int), white
        var errorDescription: String? {
            switch self {
            case .segment: return "找不到所选 WLED 分段，请刷新设备信息并重新选择。"
            case .size(let count): return "所选分段有 \(count) 颗灯珠，请将布局的输出总数调整为相同数量。"
            case .white: return "设备未报告 RGBW 能力，请选择 RGB 输出。"
            }
        }
    }

    static func resolve(_ server: WLEDServerConfig, _ state: WLEDRealtimeState) throws -> Self {
        var route = Self()
        if server.rgbw == true {
            guard state.rgbw == true else { throw Failure.white }
            route.whiteMix = server.whiteMix ?? 1
        }
        if let id = server.segmentID {
            guard let segment = state.segments?.first(where: { $0.id == id }) else { throw Failure.segment }
            if server.rgbw == true && segment.white == false { throw Failure.white }
            guard segment.length == server.layout.outputLEDCount else { throw Failure.size(segment.length) }
            route.start = segment.start
            route.length = segment.length
        }
        return route
    }

    func pattern(_ rgb: [UInt8]) -> [UInt8] {
        guard rgb.count % 3 == 0, length == nil || length == rgb.count/3 else { return [] }
        guard let whiteMix else { return rgb }
        var out = [UInt8]()
        out.reserveCapacity(rgb.count/3*4)
        for i in stride(from: 0, to: rgb.count, by: 3) {
            let w = UInt8((Double(min(rgb[i],rgb[i+1],rgb[i+2])) * whiteMix).rounded())
            out += [rgb[i]-w,rgb[i+1]-w,rgb[i+2]-w,w]
        }
        return out
    }
}

/// Use one monotonic epoch for every output queue. Delay is added to the
/// captured frame's deadline, never to completion of the preceding send.
struct LEDOutputClock: Sendable {
    var synchronized = false
    var delayMs = 0
    func deadline(_ captured: UInt64) -> UInt64 {
        let quantum: UInt64 = 8_333_333
        let common = synchronized ? ((captured + 3_000_000 + quantum-1) / quantum) * quantum : captured
        return common + UInt64(max(0,min(500,delayMs))) * 1_000_000
    }
    func nextTick(_ now: UInt64, interval: UInt64) -> UInt64 {
        let offset = UInt64(max(0,min(500,delayMs))) * 1_000_000
        return ((now - min(now,offset))/interval+1)*interval+offset
    }
}

/// Highest priority wins. A manual hold persists until explicitly resumed.
/// Locator is temporary and can only mask a local source.
public enum WLEDSource: String, Sendable {
    case idle = "空闲"
    case screen = "屏幕同步"
    case manual = "手动控制"
    case locator = "灯珠定位"
    case external = "外部控制"
    case suspended = "系统暂停"

    static func resolve(suspended: Bool, external: Bool, locator: Bool,
                        manual: Bool, screen: Bool) -> Self {
        if suspended { return .suspended }
        if external { return .external }
        if locator { return .locator }
        if manual { return .manual }
        return screen ? .screen : .idle
    }
}
