import Foundation

public enum OutputBackendKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case wled = "wled"
    case hyperion = "hyperion"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .wled: return "直连 WLED（UDP DDP）"
        case .hyperion: return "Hyperion.ng（TCP FlatBuffers）"
        }
    }

    public var shortName: String {
        switch self {
        case .wled: return "WLED"
        case .hyperion: return "Hyperion"
        }
    }
}

public enum WLEDStartCorner: String, Codable, CaseIterable, Identifiable, Sendable {
    case topLeft = "topLeft"
    case topRight = "topRight"
    case bottomRight = "bottomRight"
    case bottomLeft = "bottomLeft"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .topLeft: return "左上角"
        case .topRight: return "右上角"
        case .bottomRight: return "右下角"
        case .bottomLeft: return "左下角"
        }
    }
}

public struct WLEDLayoutConfig: Codable, Equatable, Sendable {
    public var topCount: Int
    public var rightCount: Int
    public var bottomCount: Int
    public var leftCount: Int
    public var startCorner: WLEDStartCorner
    public var clockwise: Bool
    /// 起始灯珠偏移量（沿当前起点角落与走向继续偏移多少颗灯珠，0 ..< totalLEDs）
    public var startOffset: Int
    /// 上/下边水平采样深度（对应 hyperion.ng `hdepth`，0.02 - 0.35）
    public var hDepthRatio: Double
    /// 左/右边垂直采样深度（对应 hyperion.ng `vdepth`，0.02 - 0.35）
    public var vDepthRatio: Double
    /// WLED 硬件总灯珠数（0 表示等于 totalLEDs；大于 totalLEDs 时末尾补黑）
    public var hardwareLEDCount: Int
    /// 灯珠黑名单起始索引（对应 hyperion.ng `ledBlacklist.start`）
    public var blacklistStart: Int
    /// 灯珠黑名单数量（对应 hyperion.ng `ledBlacklist.num`）
    public var blacklistCount: Int
    /// 前置屏蔽灯珠数量（0..<leadingBlacklistCount 保持熄灭，用于同时跳过前端引线与末尾重叠尾灯）
    public var leadingBlacklistCount: Int

    public init(
        topCount: Int = 30,
        rightCount: Int = 18,
        bottomCount: Int = 30,
        leftCount: Int = 18,
        startCorner: WLEDStartCorner = .bottomLeft,
        clockwise: Bool = true,
        startOffset: Int = 72,
        sampleDepthRatio: Double = 0.08,
        hDepthRatio: Double? = nil,
        vDepthRatio: Double = 0.05,
        hardwareLEDCount: Int = 120,
        blacklistStart: Int = 96,
        blacklistCount: Int = 25,
        leadingBlacklistCount: Int = 0
    ) {
        self.topCount = topCount
        self.rightCount = rightCount
        self.bottomCount = bottomCount
        self.leftCount = leftCount
        self.startCorner = startCorner
        self.clockwise = clockwise
        self.startOffset = startOffset
        self.hDepthRatio = hDepthRatio ?? sampleDepthRatio
        self.vDepthRatio = vDepthRatio
        self.hardwareLEDCount = hardwareLEDCount
        self.blacklistStart = blacklistStart
        self.blacklistCount = blacklistCount
        self.leadingBlacklistCount = leadingBlacklistCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.topCount = try c.decodeIfPresent(Int.self, forKey: .topCount) ?? 30
        self.rightCount = try c.decodeIfPresent(Int.self, forKey: .rightCount) ?? 18
        self.bottomCount = try c.decodeIfPresent(Int.self, forKey: .bottomCount) ?? 30
        self.leftCount = try c.decodeIfPresent(Int.self, forKey: .leftCount) ?? 18
        self.startCorner = try c.decodeIfPresent(WLEDStartCorner.self, forKey: .startCorner) ?? .bottomLeft
        self.clockwise = try c.decodeIfPresent(Bool.self, forKey: .clockwise) ?? true
        self.startOffset = try c.decodeIfPresent(Int.self, forKey: .startOffset) ?? 72
        let legacyDepth = try c.decodeIfPresent(Double.self, forKey: .legacySampleDepthRatio)
        self.hDepthRatio = try c.decodeIfPresent(Double.self, forKey: .hDepthRatio) ?? legacyDepth ?? 0.08
        self.vDepthRatio = try c.decodeIfPresent(Double.self, forKey: .vDepthRatio) ?? legacyDepth ?? 0.05
        self.hardwareLEDCount = try c.decodeIfPresent(Int.self, forKey: .hardwareLEDCount) ?? 120
        self.blacklistStart = try c.decodeIfPresent(Int.self, forKey: .blacklistStart) ?? 96
        self.blacklistCount = try c.decodeIfPresent(Int.self, forKey: .blacklistCount) ?? 25
        self.leadingBlacklistCount = try c.decodeIfPresent(Int.self, forKey: .leadingBlacklistCount) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(topCount, forKey: .topCount)
        try c.encode(rightCount, forKey: .rightCount)
        try c.encode(bottomCount, forKey: .bottomCount)
        try c.encode(leftCount, forKey: .leftCount)
        try c.encode(startCorner, forKey: .startCorner)
        try c.encode(clockwise, forKey: .clockwise)
        try c.encode(startOffset, forKey: .startOffset)
        try c.encode(hDepthRatio, forKey: .hDepthRatio)
        try c.encode(vDepthRatio, forKey: .vDepthRatio)
        try c.encode(hardwareLEDCount, forKey: .hardwareLEDCount)
        try c.encode(blacklistStart, forKey: .blacklistStart)
        try c.encode(blacklistCount, forKey: .blacklistCount)
        try c.encode(leadingBlacklistCount, forKey: .leadingBlacklistCount)
    }

    private enum CodingKeys: String, CodingKey {
        case topCount, rightCount, bottomCount, leftCount
        case startCorner, clockwise, startOffset
        case hDepthRatio, vDepthRatio
        case legacySampleDepthRatio = "sampleDepthRatio"
        case hardwareLEDCount, blacklistStart, blacklistCount, leadingBlacklistCount
    }

    /// 判断物理灯珠索引是否处于前置或常规黑名单屏蔽区间内。
    @inlinable
    public func isPhysicalLEDOff(_ physicalIndex: Int) -> Bool {
        if leadingBlacklistCount > 0 && physicalIndex >= 0 && physicalIndex < leadingBlacklistCount {
            return true
        }
        if blacklistCount > 0 && blacklistStart >= 0 && physicalIndex >= blacklistStart && physicalIndex - blacklistStart < blacklistCount {
            return true
        }
        return false
    }

    public var totalLEDs: Int {
        [topCount, rightCount, bottomCount, leftCount].reduce(0) { $0 + max(0, min(4096, $1)) }
    }

    /// 实际发送给 WLED 的灯珠数（包含末尾黑名单补黑）
    public var outputLEDCount: Int {
        max(totalLEDs, min(16384, hardwareLEDCount))
    }

    /// Use the same physical mapping as DDP. Overlapping exclusions count
    /// once, and hardware beyond the configured strip is never counted.
    public var mappingSummary: String {
        let mapped = WLEDDDPProtocol.activePhysicalIndices(layout: self).count
        let excluded = (0..<outputLEDCount).lazy.filter { isPhysicalLEDOff($0) }.count
        let unassigned = outputLEDCount - mapped - excluded
        var parts = ["实际映射 \(mapped) 颗", "屏蔽 \(excluded) 颗"]
        if unassigned > 0 { parts.append("未分配 \(unassigned) 颗") }
        parts.append("总输出 \(outputLEDCount) 颗")
        if mapped < totalLEDs { parts.append("有 \(totalLEDs - mapped) 个取色位置没有对应灯珠") }
        return parts.joined(separator: " · ")
    }

    public var normalizedStartOffset: Int {
        let total = totalLEDs
        guard total > 0 else { return 0 }
        let mod = startOffset % total
        return mod >= 0 ? mod : mod + total
    }
}

/// 区域取色算法。旧配置缺省时保留原本 RGB 平均行为。
public enum ColorSamplingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case mean, linearLight, meanSquared
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .mean: return "标准 RGB 平均"
        case .linearLight: return "线性光平均（SDR）"
        case .meanSquared: return "均方根平均（高光增强）"
        }
    }
}

public struct ColorCalibrationConfig: Codable, Equatable, Sendable {
    /// 可选字段确保旧配置、备份可直接读取。
    public var samplingMode: ColorSamplingMode?
    public var highPrecision: Bool?
    public var cube: CubeLUT?

    /// 亮度（0.0 - 1.0）
    public var brightness: Double
    /// 独立 RGB Gamma（0.5 - 4.0）
    public var gammaRed: Double
    public var gammaGreen: Double
    public var gammaBlue: Double
    /// 白平衡 / 通道增益（0.2 - 1.5，用于纠正偏色灯珠）
    public var gainRed: Double
    public var gainGreen: Double
    public var gainBlue: Double
    /// 饱和度增益（0.0 - 2.5，1.0 为原色）
    public var saturation: Double
    /// 暗部归零阈值（0 - 30，避免低灰底噪让灯带微亮）
    public var blackThreshold: UInt8

    public init(
        brightness: Double = 1.0,
        gammaRed: Double = 2.2,
        gammaGreen: Double = 2.2,
        gammaBlue: Double = 2.2,
        gainRed: Double = 1.0,
        gainGreen: Double = 1.0,
        gainBlue: Double = 1.0,
        saturation: Double = 1.0,
        blackThreshold: UInt8 = 0,
        samplingMode: ColorSamplingMode? = nil
    ) {
        self.brightness = brightness
        self.gammaRed = gammaRed
        self.gammaGreen = gammaGreen
        self.gammaBlue = gammaBlue
        self.gainRed = gainRed
        self.gainGreen = gainGreen
        self.gainBlue = gainBlue
        self.saturation = saturation
        self.blackThreshold = blackThreshold
        self.samplingMode = samplingMode
    }
}

public enum SmoothingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case exponential, linear
    public var id: String { rawValue }
    public var displayName: String { self == .linear ? "线性（固定收敛时间）" : "指数（时间常数）" }
}

public struct SmoothingConfig: Codable, Equatable, Sendable {
    public var adaptive: Bool?
    public var mode: SmoothingMode?
    public var enabled: Bool
    /// 过渡时间常数（毫秒，20 - 600，越大越柔顺）
    public var timeMs: Double
    /// 输出刷新率（Hz，15 - 90，独立于抓屏 FPS，低抓屏帧率也能丝滑渐变）
    public var updateFrequencyHz: Double
    /// 小于该亮度值时直接归零，防止拖尾微亮
    public var minOutputValue: UInt8

    public init(
        enabled: Bool = false,
        timeMs: Double = 140,
        updateFrequencyHz: Double = 45,
        minOutputValue: UInt8 = 0,
        mode: SmoothingMode? = nil
    ) {
        self.enabled = enabled
        self.timeMs = timeMs
        self.updateFrequencyHz = updateFrequencyHz
        self.minOutputValue = minOutputValue
        self.mode = mode
    }
}

public struct CropInsets: Codable, Equatable, Sendable {
    /// 归一化或像素裁剪（px，直接传给 SCStreamConfiguration.sourceRect 由 GPU 硬件裁剪）
    public var top: Int
    public var bottom: Int
    public var left: Int
    public var right: Int

    public init(top: Int = 0, bottom: Int = 0, left: Int = 0, right: Int = 0) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public var isZero: Bool {
        top <= 0 && bottom <= 0 && left <= 0 && right <= 0
    }
}

public struct BlackBorderConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// 单通道亮度阈值（0 - 50，默认 13 ≈ Hyperion.ng 默认 5%，RGB 三通道都低于该值视为黑边像素）
    public var threshold: UInt8
    /// 检测到黑边后向画面内多退的像素数（消除边缘抗锯齿暗边）
    public var blurRemoveCnt: Int
    /// 最大检测黑边比例（0.05 - 0.45）
    public var maxBorderRatio: Double
    /// 防抖确认帧数：连续检测到稳定黑边多少帧后才切换（对齐 Hyperion.ng 默认 50）
    public var consistentFrameCount: Int
    /// 抗波动宽容帧数：偶发不一致时保留当前黑边（对齐 Hyperion.ng 默认 10）
    public var maxInconsistentCount: Int
    /// 整帧过暗/无法判定时保持当前黑边的最大帧数，超过后回退无黑边（对齐 Hyperion.ng 默认 600）
    public var unknownFrameCount: Int

    public init(
        enabled: Bool = true,
        threshold: UInt8 = 13,
        blurRemoveCnt: Int = 1,
        maxBorderRatio: Double = 0.35,
        consistentFrameCount: Int = 50,
        maxInconsistentCount: Int = 10,
        unknownFrameCount: Int = 600
    ) {
        self.enabled = enabled
        self.threshold = threshold
        self.blurRemoveCnt = blurRemoveCnt
        self.maxBorderRatio = maxBorderRatio
        self.consistentFrameCount = consistentFrameCount
        self.maxInconsistentCount = maxInconsistentCount
        self.unknownFrameCount = unknownFrameCount
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, threshold, blurRemoveCnt, maxBorderRatio, consistentFrameCount, maxInconsistentCount, unknownFrameCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.threshold = try c.decodeIfPresent(UInt8.self, forKey: .threshold) ?? 13
        self.blurRemoveCnt = try c.decodeIfPresent(Int.self, forKey: .blurRemoveCnt) ?? 1
        self.maxBorderRatio = try c.decodeIfPresent(Double.self, forKey: .maxBorderRatio) ?? 0.35
        self.consistentFrameCount = try c.decodeIfPresent(Int.self, forKey: .consistentFrameCount) ?? 50
        self.maxInconsistentCount = try c.decodeIfPresent(Int.self, forKey: .maxInconsistentCount) ?? 10
        self.unknownFrameCount = try c.decodeIfPresent(Int.self, forKey: .unknownFrameCount) ?? 600
    }
}

public enum CaptureDynamicRangeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case sdr, hdrPQ, automatic
    public var id: String { rawValue }
    public var displayName: String { self == .automatic ? "自动识别 SDR / HDR 高光" : (self == .hdrPQ ? "HDR 10-bit PQ → SDR" : "SDR（兼容模式）") }
}

public struct CaptureConfig: Codable, Equatable, Sendable {
    /// 旧配置缺省使用 SDR；HDR 需主动开启。
    public var dynamicRange: CaptureDynamicRangeMode?
    public var adaptiveHDR: Bool?
    /// Both nil means follow the current main display. Older backups only stored the session ID.
    public var displayID: UInt32?
    public var displayUUID: UUID?
    public var targetWidth: Int
    public var targetHeight: Int
    public var maxFPS: Int
    public var showsCursor: Bool
    public var crop: CropInsets
    public var blackBorder: BlackBorderConfig

    public init(
        displayID: UInt32? = nil,
        targetWidth: Int = 320,
        targetHeight: Int = 180,
        maxFPS: Int = 25,
        showsCursor: Bool = false,
        crop: CropInsets = CropInsets(),
        blackBorder: BlackBorderConfig = BlackBorderConfig(),
        dynamicRange: CaptureDynamicRangeMode? = nil
    ) {
        self.dynamicRange = dynamicRange
        self.displayID = displayID
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.maxFPS = maxFPS
        self.showsCursor = showsCursor
        self.crop = crop
        self.blackBorder = blackBorder
    }
}

public struct HyperionServerConfig: Codable, Equatable, Sendable {
    public var host: String
    public var flatBufferPort: UInt16
    public var httpPort: UInt16
    public var useHTTPS: Bool
    public var origin: String
    public var priority: Int32
    public var authToken: String
    public var instanceID: Int

    public init(
        host: String = "127.0.0.1",
        flatBufferPort: UInt16 = 19400,
        httpPort: UInt16 = 8090,
        useHTTPS: Bool = false,
        origin: String = "WGlow",
        priority: Int32 = 120,
        authToken: String = "",
        instanceID: Int = 0
    ) {
        self.host = host
        self.flatBufferPort = flatBufferPort
        self.httpPort = httpPort
        self.useHTTPS = useHTTPS
        self.origin = origin
        self.priority = priority
        self.authToken = authToken
        self.instanceID = instanceID
    }

    public var webUIURL: URL? {
        let scheme = useHTTPS ? "https" : "http"
        return URL(string: "\(scheme)://\(host):\(httpPort)")
    }

    public var jsonRPCURL: URL? {
        let scheme = useHTTPS ? "https" : "http"
        return URL(string: "\(scheme)://\(host):\(httpPort)/json-rpc")
    }
}

public struct WLEDServerConfig: Codable, Equatable, Sendable {
    public var host: String {
        didSet { if oldValue != host { deviceID = nil } }
    }
    public var deviceID: String?
    public var policy: SourcePolicy?
    public var segments: [SegmentProfile]?
    public var whiteGain: Double?
    public var targetSegments: [Int] {
        if let segments, !segments.isEmpty { return segments.map(\.id) }
        return [segmentID ?? 0]
    }
    public var ddpPort: UInt16
    public var httpPort: UInt16
    public var layout: WLEDLayoutConfig
    public var rgbw: Bool?
    public var whiteMix: Double?
    public var segmentID: Int?
    public var delayMs: Int?

    public init(
        host: String = "wled.local",
        ddpPort: UInt16 = 4048,
        httpPort: UInt16 = 80,
        layout: WLEDLayoutConfig = WLEDLayoutConfig()
    ) {
        self.host = host
        self.ddpPort = ddpPort
        self.httpPort = httpPort
        self.layout = layout
    }

    public static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253,
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !host.contains(where: { "/@?#".contains($0) }) else { return false }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = 80
        return components.url?.host != nil && (!host.contains(":") || (host.hasPrefix("[") && host.hasSuffix("]")))
    }

    public var baseHTTPURL: URL? {
        URL(string: "http://\(host):\(httpPort)")
    }
}

/// 单个独立的灯带实例配置。多个实例若指向同一显示器，会共享同一路 `SCStream` 抓屏流以节省 CPU。
public struct LEDInstanceConfig: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var backendKind: OutputBackendKind
    public var wled: WLEDServerConfig
    public var hyperion: HyperionServerConfig
    public var capture: CaptureConfig
    public var calibration: ColorCalibrationConfig
    public var smoothing: SmoothingConfig

    public init(
        id: UUID = UUID(),
        name: String = "WLED 灯带",
        isEnabled: Bool = true,
        backendKind: OutputBackendKind = .wled,
        wled: WLEDServerConfig = WLEDServerConfig(),
        hyperion: HyperionServerConfig = HyperionServerConfig(),
        capture: CaptureConfig = CaptureConfig(),
        calibration: ColorCalibrationConfig = ColorCalibrationConfig(),
        smoothing: SmoothingConfig = SmoothingConfig()
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.backendKind = backendKind
        self.wled = wled
        self.hyperion = hyperion
        self.capture = capture
        self.calibration = calibration
        self.smoothing = smoothing
    }
}

public enum MenuBarIconStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case monochrome = "monochrome"
    case colorful = "colorful"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .monochrome: return "单色"
        case .colorful: return "彩色"
        }
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    /// The menu targets enabled WLEDs. Prefer the device being edited when eligible.
    public var menuEffectsDeviceID: UUID? {
        let candidates = instances.lazy.filter { $0.isEnabled && $0.backendKind == .wled }
        return (candidates.first { $0.id == selectedInstanceID } ?? candidates.first)?.id
    }

    public var autoStartCaptureOnLaunch: Bool
    // Absent on existing profiles. A pending first setup must survive the
    // system-requested restart after granting screen recording permission.
    var setupPending: Bool?
    public var needsSetup: Bool { instances.isEmpty || setupPending == true }

    static var unconfigured: AppConfig {
        var profile = AppConfig(autoStartCaptureOnLaunch: false, instances: [])
        profile.setupPending = true
        return profile
    }
    public var powerPolicy: CapturePowerPolicy
    public var menuBarIconStyle: MenuBarIconStyle
    public var instances: [LEDInstanceConfig]
    public var selectedInstanceID: UUID?

    public init(
        autoStartCaptureOnLaunch: Bool = true,
        powerPolicy: CapturePowerPolicy = CapturePowerPolicy(),
        menuBarIconStyle: MenuBarIconStyle = .monochrome,
        instances: [LEDInstanceConfig] = [LEDInstanceConfig()],
        selectedInstanceID: UUID? = nil
    ) {
        self.autoStartCaptureOnLaunch = autoStartCaptureOnLaunch
        self.powerPolicy = powerPolicy
        self.menuBarIconStyle = menuBarIconStyle
        self.instances = instances
        self.selectedInstanceID = selectedInstanceID ?? self.instances.first?.id
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.setupPending = try c.decodeIfPresent(Bool.self, forKey: .setupPending)
        self.autoStartCaptureOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoStartCaptureOnLaunch) ?? true
        self.powerPolicy = try c.decodeIfPresent(CapturePowerPolicy.self, forKey: .powerPolicy) ?? CapturePowerPolicy()
        self.menuBarIconStyle = try c.decodeIfPresent(MenuBarIconStyle.self, forKey: .menuBarIconStyle) ?? .monochrome
        let decodedInstances = try c.decodeIfPresent([LEDInstanceConfig].self, forKey: .instances) ?? []
        self.instances = decodedInstances
        self.selectedInstanceID = try c.decodeIfPresent(UUID.self, forKey: .selectedInstanceID)
    }

    private enum CodingKeys: String, CodingKey {
        case setupPending, autoStartCaptureOnLaunch, powerPolicy, menuBarIconStyle, instances, selectedInstanceID
    }

    private static let storageKey = "com.hyperionswift.config.v3"

    private static var largeProfile: URL {
        URL.applicationSupportDirectory.appending(path: Bundle.main.bundleIdentifier ?? "WGlow").appending(path: "large-profile.json")
    }

    public static func load() -> AppConfig {
        load(from: .standard)
    }

    static func load(from defaults: UserDefaults) -> AppConfig {
        let saved = defaults.data(forKey: storageKey)
        guard let data = (saved == Data() ? try? Data(contentsOf: largeProfile) : saved) else { return .unconfigured }
        guard let decoded = try? JSONDecoder().decode(AppConfig.self, from: data),
              (try? decoded.validate()) != nil else {
            // 不允许异常的持久化配置自动接管默认 IP。
            return .unconfigured
        }
        var normalized = decoded
        var ids = Set<UUID>()
        for i in normalized.instances.indices where !ids.insert(normalized.instances[i].id).inserted {
            normalized.instances[i].id = UUID()
            ids.insert(normalized.instances[i].id)
        }
        return normalized
    }

    public func save() { save(to: .standard) }

    func save(to defaults: UserDefaults) {
        if (try? validate()) != nil, let data = try? JSONEncoder().encode(self) {
            if data.count >= 1_000_000 {
                // Keep large 3D LUTs out of the preferences daemon. Publish
                // the marker only after a complete, atomic file replacement.
                do {
                    try FileManager.default.createDirectory(at: Self.largeProfile.deletingLastPathComponent(),
                        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try data.write(to: Self.largeProfile, options: .atomic)
                    defaults.set(Data(), forKey: Self.storageKey)
                } catch { NSLog("WGlow: could not persist large color profile") }
            } else {
                defaults.set(data, forKey: Self.storageKey)
            }
        }
    }

    public enum ConfigIOError: LocalizedError, Equatable, Sendable {
        case emptyInstances
        case invalidFormat(String)

        public var errorDescription: String? {
            switch self {
            case .emptyInstances:
                return "配置文件中没有包含任何输出实例。"
            case .invalidFormat(let msg):
                return "配置文件格式无效：\(msg)"
            }
        }
    }

    /// 校验 UI、导入及已保存配置，防止传输长度溢出和重复接管同一端点。
    public func validate() throws {
        guard !instances.isEmpty else { throw ConfigIOError.emptyInstances }
        guard instances.count <= 32 else { throw ConfigIOError.invalidFormat("最多支持 32 个输出实例") }
        var activeEndpoints = Set<String>()
        func inRange(_ value: Double, _ range: ClosedRange<Double>) -> Bool {
            value.isFinite && range.contains(value)
        }
        for inst in instances {
            func fail(_ reason: String) -> ConfigIOError { .invalidFormat("\(inst.name)：\(reason)") }
            let layout = inst.wled.layout
            let cap = inst.capture
            let color = inst.calibration
            let smoothing = inst.smoothing
            guard [layout.topCount, layout.rightCount, layout.bottomCount, layout.leftCount].allSatisfy({ (0...4096).contains($0) }),
                  (0...16384).contains(layout.hardwareLEDCount),
                  [layout.blacklistStart, layout.blacklistCount, layout.leadingBlacklistCount].allSatisfy({ (0...16384).contains($0) }),
                  (-16384...16384).contains(layout.startOffset),
                  inRange(layout.hDepthRatio, 0.02...0.35), inRange(layout.vDepthRatio, 0.02...0.35) else {
                throw fail("灯珠布局超出有效范围")
            }
            guard (16...640).contains(cap.targetWidth), (9...360).contains(cap.targetHeight),
                  (1...120).contains(cap.maxFPS),
                  [cap.crop.top, cap.crop.bottom, cap.crop.left, cap.crop.right].allSatisfy({ (0...20000).contains($0) }),
                  (0...64).contains(cap.blackBorder.blurRemoveCnt),
                  (1...10000).contains(cap.blackBorder.consistentFrameCount),
                  (0...10000).contains(cap.blackBorder.maxInconsistentCount),
                  (1...10000).contains(cap.blackBorder.unknownFrameCount),
                  inRange(cap.blackBorder.maxBorderRatio, 0.05...0.45) else { throw fail("采集参数超出有效范围") }
            guard inRange(color.brightness, 0...1), inRange(color.saturation, 0...2.5),
                  [color.gammaRed, color.gammaGreen, color.gammaBlue].allSatisfy({ inRange($0, 0.5...4) }),
                  [color.gainRed, color.gainGreen, color.gainBlue].allSatisfy({ inRange($0, 0...2) }),
                  inRange(smoothing.timeMs, 20...600), inRange(smoothing.updateFrequencyHz, 15...90) else {
                throw fail("色彩或平滑参数超出有效范围")
            }
            let host: String
            let key: String
            switch inst.backendKind {
            case .wled:
                guard inst.wled.policy?.valid != false, inRange(inst.wled.whiteGain ?? 1, 0...2),
                      SegmentProfile.valid(inst.wled.segments ?? []),
                      inRange(inst.wled.whiteMix ?? 1, 0...1), (0...500).contains(inst.wled.delayMs ?? 0),
                      (0...255).contains(inst.wled.segmentID ?? 0) else { throw fail("白色通道、分段或延迟参数无效") }
                host = inst.wled.host
                guard inst.wled.httpPort > 0, inst.wled.ddpPort > 0, layout.totalLEDs > 0 else { throw fail("WLED 端口或灯珠数量无效") }
                key = "wled:\(host.lowercased()):\(inst.wled.httpPort)"
            case .hyperion:
                host = inst.hyperion.host
                guard inst.hyperion.flatBufferPort > 0, inst.hyperion.httpPort > 0,
                      (100...199).contains(inst.hyperion.priority) else { throw fail("Hyperion 端口无效或优先级不在 100...199") }
                key = "hyperion:\(host.lowercased()):\(inst.hyperion.flatBufferPort):\(inst.hyperion.priority)"
            }
            guard !host.isEmpty, host == host.trimmingCharacters(in: .whitespacesAndNewlines),
                  !host.contains("/"), !host.contains("@"), !host.contains("?"), !host.contains("#"),
                  host.count <= 253 else { throw fail("主机地址无效") }
            if inst.isEnabled {
                guard activeEndpoints.insert(key).inserted else { throw fail("输出端点重复") }
                if inst.backendKind == .wled {
                    let ddpKey = "ddp:\(host.lowercased()):\(inst.wled.ddpPort)"
                    guard activeEndpoints.insert(ddpKey).inserted else { throw fail("DDP 输出端点重复") }
                }
            }
        }
    }

    /// 导出为可读的格式化 JSON 数据（键有序，便于备份与对比）。
    public func exportJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// 从 JSON 数据导入并校验配置，兼容旧版缺少新可选字段的备份文件。
    public static func importJSONData(_ data: Data) throws -> AppConfig {
        var decoded: AppConfig
        do {
            decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw ConfigIOError.invalidFormat(error.localizedDescription)
        }
        guard !decoded.instances.isEmpty else {
            throw ConfigIOError.emptyInstances
        }

        try decoded.validate()

        // 若手动编辑 JSON 导致实例 ID 重复，则自动重新分配唯一 ID
        var seenIDs = Set<UUID>()
        for i in decoded.instances.indices {
            if !seenIDs.insert(decoded.instances[i].id).inserted {
                decoded.instances[i].id = UUID()
                seenIDs.insert(decoded.instances[i].id)
            }
        }

        if let sel = decoded.selectedInstanceID,
           decoded.instances.contains(where: { $0.id == sel }) {
            // 保留有效的选中实例
        } else {
            decoded.selectedInstanceID = decoded.instances.first?.id
        }
        return decoded
    }
}

