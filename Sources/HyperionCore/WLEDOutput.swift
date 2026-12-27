import Foundation

public struct WLEDSegment: Equatable, Codable, Sendable, Identifiable {
    public let id: Int
    public let start: Int
    public let stop: Int
    public let white: Bool?
    public let effect: Int
    public var color: [Int]? = nil
    public var isOn: Bool? = nil
    public var length: Int { stop - start }

    static func parse(_ raw: [[String: Any]]) -> [Self] {
        raw.compactMap { value in
            guard let id = value["id"] as? Int, (0...255).contains(id),
                  let start = value["start"] as? Int, let stop = value["stop"] as? Int,
                  start >= 0, start < stop, stop <= 65535 else { return nil }
            return Self(id: id, start: start, stop: stop,
                        white: (value["lc"] as? Int).map { $0 & 2 != 0 },
                        effect: value["fx"] as? Int ?? 0,
                        color: (value["col"] as? [[Int]])?.first,
                        isOn: value["on"] as? Bool)
        }
    }
}

public enum SegmentRegion: String, Codable, CaseIterable, Sendable {
    case top = "上边", bottom = "下边", left = "左边", right = "右边"
    case perimeter = "四边布局", ambient = "全屏平均", solid = "固定颜色"
}

public struct SegmentProfile: Identifiable, Equatable, Codable, Sendable {
    public var id: Int
    public var region: SegmentRegion = .top
    public var reverse = false
    public var brightness = 1.0
    public var gamma = 1.0
    public var red = 1.0
    public var green = 1.0
    public var blue = 1.0
    public init(id: Int) { self.id = id }

    static func valid(_ list: [Self]) -> Bool {
        list.count <= 32 && Set(list.map(\.id)).count == list.count && list.allSatisfy { p in
            (0...255).contains(p.id) && (0.5...3).contains(p.gamma)
                && [p.red,p.green,p.blue,p.brightness].allSatisfy { (0...1).contains($0) }
        }
    }
}

struct SegmentSpan: Equatable, Sendable {
    let profile: SegmentProfile
    let start: Int
    let count: Int
    func layout(_ common: WLEDLayoutConfig) -> WLEDLayoutConfig {
        if profile.region == .perimeter { return common }
        let region = profile.region
        let n = (region == .ambient || region == .solid) ? 1 : count
        return WLEDLayoutConfig(topCount: region == .top || region == .ambient || region == .solid ? n : 0,
                                rightCount: region == .right ? n : 0, bottomCount: region == .bottom ? n : 0,
                                leftCount: region == .left ? n : 0, startCorner: .topLeft,
                                clockwise: region != .bottom && region != .left, startOffset: 0,
                                hDepthRatio: common.hDepthRatio, vDepthRatio: common.vDepthRatio,
                                hardwareLEDCount: n, blacklistStart: 0, blacklistCount: 0)
    }
}

struct WLEDOutputRoute: Equatable, Sendable {
    var whiteMix: Double?
    var whiteGain = 1.0
    var spans = [SegmentSpan]()
    var start = 0
    var length: Int?
    var channels: Int { whiteMix == nil ? 3 : 4 }
    var offset: Int { start * channels }

    enum Failure: LocalizedError {
        case segment, size(Int), white, overlap
        var errorDescription: String? {
            switch self {
            case .overlap: return "分段重复、相互重叠或长度超出限制，请检查映射。"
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
            route.whiteGain = server.whiteGain ?? 1
        }
        if let profiles = server.segments, !profiles.isEmpty {
            guard SegmentProfile.valid(profiles) else { throw Failure.overlap }
            for profile in profiles {
                guard let segment = state.segments?.first(where: { $0.id == profile.id }) else { throw Failure.segment }
                guard segment.length <= 4096, segment.length > 0, !route.spans.contains(where: {
                    $0.start < segment.stop && $0.start + $0.count > segment.start
                }) else { throw Failure.overlap }
                if server.rgbw == true && segment.white == false { throw Failure.white }
                if profile.region == .perimeter && segment.length != server.layout.outputLEDCount { throw Failure.size(segment.length) }
                route.spans.append(SegmentSpan(profile: profile, start: segment.start, count: segment.length))
            }
            route.spans.sort { $0.start < $1.start }
            guard route.spans.reduce(0, { $0 + $1.count }) <= 16384 else { throw Failure.overlap }
            return route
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

    // One logical DDP frame, sparse destination offsets. PUSH only the
    // last fragment. No padding across gaps owned by other segments.
    func packets(_ bytes: [UInt8], sequence: UInt8) -> [Data] {
        if spans.isEmpty {
            return WLEDDDPProtocol.buildPackets(rgbBytes: bytes, sequence: sequence, rgbw: channels == 4, baseOffset: offset)
        }
        guard bytes.count == spans.reduce(0, { $0 + $1.count * channels }) else { return [] }
        var result = [Data]()
        var cursor = 0
        for span in spans {
            let base = span.start * channels - cursor
            let end = cursor + span.count * channels
            while cursor < end {
                let n = min(WLEDDDPProtocol.maxPayloadBytes, end - cursor)
                var packet = Data()
                WLEDDDPProtocol.writePacket(rgbBytes: bytes, offset: cursor, length: n, sequence: sequence,
                    isLast: cursor+n == bytes.count, rgbw: channels == 4, baseOffset: base, into: &packet)
                result.append(packet)
                cursor += n
            }
        }
        return result
    }

    func pattern(_ rgb: [UInt8]) -> [UInt8] {
        guard spans.isEmpty, rgb.count % 3 == 0, length == nil || length == rgb.count/3 else { return [] }
        guard let whiteMix else { return rgb }
        var out = [UInt8]()
        out.reserveCapacity(rgb.count/3*4)
        for i in stride(from: 0, to: rgb.count, by: 3) {
            let w = UInt8((Double(min(rgb[i],rgb[i+1],rgb[i+2])) * whiteMix).rounded())
            out += [rgb[i]-w,rgb[i+1]-w,rgb[i+2]-w,UInt8(clamping: Int((Double(w)*whiteGain).rounded()))]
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
