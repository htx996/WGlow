import Foundation
import Combine
import AppKit
import CoreVideo
import CoreGraphics
import Network

public struct InstanceRuntimeState: Equatable, Sendable {
    public var status: ConnectionStatus = .disconnected
    public var latencyMedianMs: Double?
    public var latencyP95Ms: Double?
    public var sentFPS: Double = 0
    public var droppedFrames: Int = 0
    public var resolution: String = "-"
    public var detectedBorder: DetectedBorder = .zero
    public var isPausedForOverride: Bool = false
    public var wledInfo: WLEDDeviceInfo?
    public var hyperionInfo: HyperionServerInfo?
    public var lastError: String?
    public var needsWLEDLiveTakeover = false

    public init() {}
}

private struct StreamSignature: Hashable {
    let displayID: UInt32
    let adaptiveHDR: Bool
    let dynamicRange: CaptureDynamicRangeMode
    let targetWidth: Int
    let targetHeight: Int
    let maxFPS: Int
    let showsCursor: Bool
    let cropTop: Int
    let cropBottom: Int
    let cropLeft: Int
    let cropRight: Int
    let blackBorderEnabled: Bool
    let blackBorderThreshold: UInt8
    let blackBorderBlur: Int
    let blackBorderMaxRatio: Int
    let blackBorderConfirm: Int
    let blackBorderMaxInconsistent: Int
    let blackBorderUnknownCount: Int

    init(config: CaptureConfig, resolvedDisplayID: UInt32) {
        self.displayID = resolvedDisplayID
        self.adaptiveHDR = config.dynamicRange == .hdrPQ && config.adaptiveHDR == true
        self.dynamicRange = config.dynamicRange ?? .sdr
        self.targetWidth = config.targetWidth
        self.targetHeight = config.targetHeight
        self.maxFPS = config.maxFPS
        self.showsCursor = config.showsCursor
        self.cropTop = config.crop.top
        self.cropBottom = config.crop.bottom
        self.cropLeft = config.crop.left
        self.cropRight = config.crop.right
        self.blackBorderEnabled = config.blackBorder.enabled
        self.blackBorderThreshold = config.blackBorder.threshold
        self.blackBorderBlur = config.blackBorder.blurRemoveCnt
        self.blackBorderMaxRatio = Int((config.blackBorder.maxBorderRatio * 100).rounded())
        self.blackBorderConfirm = config.blackBorder.consistentFrameCount
        self.blackBorderMaxInconsistent = config.blackBorder.maxInconsistentCount
        self.blackBorderUnknownCount = config.blackBorder.unknownFrameCount
    }
}

private final class SharedStreamGroup: @unchecked Sendable {
    let signature: StreamSignature
    let captureManager: ScreenCaptureManager
    let imageProcessor: ImageProcessor
    var memberInstanceIDs: [UUID] = []
    var captureConfig: CaptureConfig
    // 启动采集流后冻结的不可变输出列表，避免采集线程读取 @MainActor runners 字典
    var wledRunners: [WLEDDirectClient] = []
    var hyperionRunners: [HyperionFlatBufferClient] = []
    var needsFullRGB: Bool = false

    private var lastResolutionWidth: Int = 0
    private var lastResolutionHeight: Int = 0
    private var cachedResolutionString: String = "-"
    private var lastHDR = false

    init(signature: StreamSignature, captureConfig: CaptureConfig) {
        self.signature = signature
        self.captureConfig = captureConfig
        self.captureManager = ScreenCaptureManager(label: "com.hyperionswift.capture.\(signature.displayID)")
        self.imageProcessor = ImageProcessor()
    }

    func resolutionString(width: Int, height: Int, hdr: Bool = false) -> String {
        if width != lastResolutionWidth || height != lastResolutionHeight || hdr != lastHDR {
            lastResolutionWidth = width
            lastResolutionHeight = height
            lastHDR = hdr
            cachedResolutionString = "\(width)×\(height)" + (hdr ? " HDR→SDR" : "")
        }
        return cachedResolutionString
    }
}

private final class InstanceOutputRunner: @unchecked Sendable {
    let id: UUID
    let backendKind: OutputBackendKind
    let wledClient: WLEDDirectClient?
    let flatBufferClient: HyperionFlatBufferClient?

    init(id: UUID, backendKind: OutputBackendKind) {
        self.id = id
        self.backendKind = backendKind
        switch backendKind {
        case .wled:
            self.wledClient = WLEDDirectClient()
            self.flatBufferClient = nil
        case .hyperion:
            self.wledClient = nil
            self.flatBufferClient = HyperionFlatBufferClient()
        }
    }

    func stop() {
        wledClient?.stop()
        flatBufferClient?.stop(clearPriority: true)
    }

    func stopAndWait() async {
        await wledClient?.stopAndWait()
        await flatBufferClient?.stopAndWait()
    }
}

/// 空闲定位时复用单条 UDP 连接与包缓冲，避免每 0.4s 反复创建/销毁 NWConnection。
private final class PersistentLocatorSender: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.hyperionswift.wled.locator", qos: .userInitiated)
    private var connection: NWConnection?
    private var activeHost: String?
    private var activePort: UInt16?
    private var pendingRGB: [UInt8]?
    private var packetScratch = Data()
    private var sequence: UInt8 = 1

    private var route = WLEDOutputRoute()
    func send(server: WLEDServerConfig, route: WLEDOutputRoute, rgbBytes: [UInt8]) {
        guard !rgbBytes.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.route = route
            if self.activeHost != server.host || self.activePort != server.ddpPort || self.connection == nil {
                self.connection?.cancel()
                self.connection = nil
                self.activeHost = server.host
                self.activePort = server.ddpPort
                self.pendingRGB = rgbBytes

                guard let port = NWEndpoint.Port(rawValue: server.ddpPort) else { return }
                let conn = NWConnection(host: NWEndpoint.Host(server.host), port: port, using: .udp)
                self.connection = conn
                conn.stateUpdateHandler = { [weak self, weak conn] state in
                    guard let self, let conn, conn === self.connection else { return }
                    switch state {
                    case .ready:
                        if let pending = self.pendingRGB {
                            self.pendingRGB = nil
                            self.transmit(pending, via: conn)
                        }
                    case .failed:
                        conn.cancel()
                        self.connection = nil
                        self.activeHost = nil
                        self.activePort = nil
                        self.pendingRGB = nil
                    default:
                        break
                    }
                }
                conn.start(queue: self.queue)
                return
            }

            guard let conn = self.connection else { return }
            if conn.state == .ready {
                self.pendingRGB = nil
                self.transmit(rgbBytes, via: conn)
            } else {
                self.pendingRGB = rgbBytes
            }
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.connection?.cancel()
            self.connection = nil
            self.activeHost = nil
            self.activePort = nil
            self.pendingRGB = nil
        }
    }

    private func transmit(_ rgbBytes: [UInt8], via conn: NWConnection) {
        let seq = sequence
        sequence = (sequence &+ 1) & 0x0F
        if sequence == 0 { sequence = 1 }

        if rgbBytes.count <= WLEDDDPProtocol.maxPayloadBytes {
            WLEDDDPProtocol.writePacket(
                rgbBytes: rgbBytes,
                offset: 0,
                length: rgbBytes.count,
                sequence: seq,
                isLast: true,
                rgbw: route.channels == 4, baseOffset: route.offset,
                into: &packetScratch
            )
            conn.send(content: packetScratch, completion: .idempotent)
        } else {
            let packets = WLEDDDPProtocol.buildPackets(rgbBytes: rgbBytes, sequence: seq, rgbw: route.channels == 4, baseOffset: route.offset)
            for packet in packets {
                conn.send(content: packet, completion: .idempotent)
            }
        }
    }
}

private struct PushedWLEDParams: Equatable {
    let layout: WLEDLayoutConfig
    let calibration: ColorCalibrationConfig
    let smoothing: SmoothingConfig
}

public enum LEDLocatorMode: Equatable, Sendable {
    case edges
    case cornerWizard
}

@MainActor
public final class AppController: ObservableObject {
    @Published public var config: AppConfig {
        didSet {
            scheduleConfigSave()
            pushLiveParametersToRunners()
            if !config.powerPolicy.resumeAfterWake && powerGate.pendingResume {
                cancelPendingResume()
            }
        }
    }

    @Published public private(set) var isCapturing = false
    @Published public private(set) var isWaitingForResume = false
    @Published public private(set) var displays: [DisplayInfo] = []
    @Published public private(set) var hasPermission: Bool = ScreenCaptureManager.hasScreenCapturePermission()
    @Published public private(set) var runtimeStates: [UUID: InstanceRuntimeState] = [:]
    @Published public private(set) var captureFPS: Double = 0
    @Published public private(set) var activeStreamCount: Int = 0
    @Published public private(set) var globalError: String?
    @Published public var launchAtLogin: Bool = LaunchAtLoginManager.isEnabled

    // 用于 Hyperion.ng 实例的校色草稿（避免 SwiftUI @State 依赖宏插件）
    @Published public var hyperionAdjustmentDraft: HyperionAdjustment = HyperionAdjustment()
    /// 当前设置窗口选中的分页索引（避免 SwiftUI @State 依赖宏插件）
    @Published public var selectedSettingsTab: Int = 0
    /// 正在进行物理定位的实例 ID
    @Published public var locatingInstanceID: UUID?
    /// 当前物理定位模式（四边分色 / 四角向导游标）
    @Published public var locatorMode: LEDLocatorMode = .edges
    /// 四角向导当前高亮的物理灯珠索引
    @Published public var cornerWizardCursor: Int = 0 {
        didSet {
            if cornerWizardCursor != oldValue,
               locatingInstanceID != nil,
               locatorMode == .cornerWizard {
                sendCurrentLocatorFrame(togglePulse: false)
            }
        }
    }
    /// 四角向导已记录的四个物理角点索引
    @Published public var cornerWizardCorners: [WLEDStartCorner: Int] = [:]
    /// 四角向导可选的起始位置：之前的灯珠（0..<activeStart）自动进入黑名单
    @Published public var cornerWizardActiveStart: Int?
    /// 四角向导可选的结束位置：重叠前最后一颗有效物理灯珠索引
    @Published public var cornerWizardActiveEnd: Int?
    /// 四角向导校验错误提示
    @Published public var cornerWizardError: String?
    /// 添加 WLED 实例弹窗与局域网扫描状态
    @Published public var isPresentingAddWLEDSheet = false
    @Published public var isScanningWLED = false
    @Published public var discoveredWLEDDevices: [WLEDDiscoveredDevice] = []
    @Published public var manualWLEDHost: String = "" {
        didSet {
            if manualWLEDHost != oldValue {
                manualWLEDProbeResult = nil
                manualWLEDError = nil
            }
        }
    }
    @Published public var manualWLEDDDPPort: UInt16 = 4048
    @Published public var manualWLEDHTTPPort: UInt16 = 80 {
        didSet {
            if manualWLEDHTTPPort != oldValue {
                manualWLEDProbeResult = nil
                manualWLEDError = nil
            }
        }
    }
    @Published public var manualWLEDProbeResult: WLEDDiscoveredDevice?
    @Published public var cubeImportError: String?
    @Published public var manualWLEDError: String?
    @Published public var isProbingManualWLED = false
    /// 配置导入/导出状态提示
    @Published public var configBackupMessage: String?
    @Published public var configBackupIsError = false
    /// 重命名实例弹窗状态
    @Published public var renamingInstanceID: UUID?
    @Published public var renameDraft: String = ""
    /// 控制 statsTimer 是否按需运行与推送 @Published 刷新（空闲且无可见窗口时完全停表，零后台唤醒）
    public var isUIVisible: Bool = false {
        didSet {
            if isUIVisible != oldValue {
                updateStatsTimerState()
            }
        }
    }
    /// 当缺少屏幕录制权限时回调 UI 层弹出引导窗口
    public var onPermissionRequired: (() -> Void)?

    public let wledJSONClient = WLEDJSONClient()
    public let hyperionJSONRPCClient = HyperionJSONRPCClient()

    private var streamGroups: [StreamSignature: SharedStreamGroup] = [:]
    private var runners: [UUID: InstanceOutputRunner] = [:]
    private var locatorTimer: Timer?
    private var locatorPulseOn = false
    private var lastSentLocatorLayout: WLEDLayoutConfig?
    private let locatorSender = PersistentLocatorSender()
    private var discoveryTask: Task<Void, Never>?
    private var configSaveWorkItem: DispatchWorkItem?
    private var lastPushedWLEDParams: [UUID: PushedWLEDParams] = [:]
    // 原设备地址与状态随接管记录保存，删除/改 IP 后仍能释放旧设备。
    private struct WLEDLease: Sendable {
        var record: WLEDRecoveryRecord
        var route = WLEDOutputRoute()
        let server: WLEDServerConfig
        var original: WLEDRealtimeState { record.original }
        var pendingReleasePower: WLEDReleasePower?
        var localIP: String?
        var yielded = false
        var resumeOnPower = false

        func release(using client: WLEDJSONClient, power: WLEDReleasePower) async throws {
            if yielded {
                try await record.recover(read: { try await client.readRealtimeState(config: server) },
                                         write: { try await client.setState($0, config: server) })
                return
            }
            let current = try await client.readRealtimeState(config: server)
            let payload = try record.restoration(current: current, power: power, localIP: localIP)
            try await client.setState(payload, config: server)
        }
    }

    private var journal: WLEDRecoveryStore?
    @Published public private(set) var pendingWLEDRecovery: [UUID: String] = [:]
    @Published public private(set) var recoveringWLED = false
    private var manualWrites: [UUID: Task<Void, Never>] = [:]
    private var manualSequence: [UUID: UInt64] = [:]
    private var locatorRequest = UUID()
    private var locatorRoute = WLEDOutputRoute()
    private var locatorServer: WLEDServerConfig?
    private var locatorRecord: WLEDRecoveryRecord?
    private var nextLocatorCheck: TimeInterval = 0
    private var pausedBeforeLocator = false
    private var nextWLEDCheck: TimeInterval = 0
    private var checkingWLED: Set<UUID> = []

    private func openJournal() throws -> WLEDRecoveryStore {
        if let journal { return journal }
        let store = try WLEDRecoveryStore()
        journal = store
        return store
    }

    private func deferRecovery(id: UUID, reason: String) {
        guard let lease = wledLeases.removeValue(forKey: id) else { return }
        pendingWLEDRecovery[id] = "\(lease.server.host) · \(reason)"
    }

    public func discardWLEDRecovery(id: UUID) {
        guard !recoveringWLED, pendingWLEDRecovery[id] != nil, wledLeases[id] == nil else { return }
        do {
            try openJournal().save(nil, for: id)
            pendingWLEDRecovery[id] = nil
        } catch { globalError = error.localizedDescription }
    }

    public func retryWLEDRecovery() async {
        guard lifecycleTask == nil, manualWrites.isEmpty, !isShuttingDown else { return }
        let generation = lifecycleGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.restoreInterruptedSessions()
        }
        lifecycleTask = task
        await task.value
        if generation == lifecycleGeneration { lifecycleTask = nil }
    }

    private func restoreInterruptedSessions() async {
        let store: WLEDRecoveryStore
        do { store = try openJournal() }
        catch { globalError = error.localizedDescription; return }
        let pending = store.records.filter { wledLeases[$0.key] == nil }
        guard !pending.isEmpty else { return }
        recoveringWLED = true
        defer { recoveringWLED = false }
        await withTaskGroup(of: (UUID, String?).self) { tasks in
            for (id, record) in pending {
                tasks.addTask { [wledJSONClient] in
                    for attempt in 0...1 {
                        do {
                            try await record.recover(
                                read: { try await wledJSONClient.readRealtimeState(config: record.server) },
                                write: { try await wledJSONClient.setState($0, config: record.server) }
                            )
                            return (id, nil)
                        } catch WLEDRecoveryError.active where attempt == 0 {
                            // Allow a recently interrupted DDP sender to expire naturally.
                            try? await Task.sleep(nanoseconds: 2_600_000_000)
                        } catch { return (id, error.localizedDescription) }
                    }
                    return (id, WLEDRecoveryError.active.localizedDescription)
                }
            }
            for await (id, error) in tasks {
                if let error {
                    pendingWLEDRecovery[id] = "\(pending[id]?.host ?? "WLED") · \(error)"
                } else {
                    do {
                        try store.save(nil, for: id)
                        pendingWLEDRecovery[id] = nil
                    } catch { pendingWLEDRecovery[id] = error.localizedDescription }
                }
            }
        }
    }

    private var wledLeases: [UUID: WLEDLease] = [:]
    private var lifecycleTask: Task<Void, Never>?
    @Published public private(set) var captureRequested = false
    @Published public private(set) var displayWaitMessage: String?
    private var displayWaitTask: Task<Void, Never>?
    private var lifecycleGeneration: UInt64 = 0
    private var requestedReleasePower: WLEDReleasePower = .turnOff
    private var recoveryTask: Task<Void, Never>?
    private var recoveryDelay: TimeInterval = 1

    private let statsLock = NSLock()
    private var capturedCountWindow = 0
    private var sentCountByInstance: [UUID: Int] = [:]
    private var droppedCountByInstance: [UUID: Int] = [:]
    private var latestResolutionByInstance: [UUID: String] = [:]
    private var latestBorderByInstance: [UUID: DetectedBorder] = [:]

    private var statsTimer: Timer?
    private var powerGate = CapturePowerGate()
    private var resumeTask: Task<Void, Never>?
    private var isShuttingDown = false

    public convenience init() {
        self.init(config: AppConfig.load(), recoveryStore: nil)
    }

    init(config: AppConfig, recoveryStore: WLEDRecoveryStore?) {
        self.config = config
        self.journal = recoveryStore
        if self.config.selectedInstanceID == nil {
            self.config.selectedInstanceID = self.config.instances.first?.id
        }
        registerSleepWakeNotifications()
        // Seed available state on launch; lock notification remains latched until explicit unlock.
        let session = Self.currentSession()
        powerGate.observe(.lock(session.locked), input: [])
        if session.onConsole == false { powerGate.observe(.inactiveSession(true), input: []) }
        powerGate.observe(.displaySleep(CGDisplayIsAsleep(CGMainDisplayID()) != 0), input: [])
        updateStatsTimerState()
    }

    /// 由 AppDelegate 在回调绑定完成后调用，确保启动自动运行及权限弹窗顺序正确。
    public func handleAppLaunched() {
        let generation = lifecycleGeneration
        Task { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else { return }
            if self.config.autoStartCaptureOnLaunch {
                await self.startCapture()
                if self.displays.isEmpty && !self.captureRequested { await self.refreshDisplays() }
            } else {
                await self.refreshDisplays()
                guard self.lifecycleGeneration == generation else { return }
                await self.retryWLEDRecovery()
            }
        }
    }

    public var selectedInstanceIndex: Int? {
        if let id = config.selectedInstanceID,
           let idx = config.instances.firstIndex(where: { $0.id == id }) {
            return idx
        }
        return config.instances.isEmpty ? nil : 0
    }

    public var selectedInstance: LEDInstanceConfig? {
        guard let idx = selectedInstanceIndex else { return nil }
        return config.instances[idx]
    }

    public func activeSource(for id: UUID) -> WLEDSource {
        WLEDSource.resolve(suspended: isShuttingDown || powerGate.shouldSuspend(policy: config.powerPolicy),
                           external: wledLeases[id]?.yielded == true || state(for: id).needsWLEDLiveTakeover,
                           locator: locatingInstanceID == id, manual: state(for: id).isPausedForOverride,
                           screen: runners[id]?.wledClient != nil)
    }

    public func state(for id: UUID) -> InstanceRuntimeState {
        runtimeStates[id] ?? InstanceRuntimeState()
    }

    /// 立即落盘尚未执行的防抖配置保存（应用退出前调用）。
    public func flushConfigSave() {
        guard let item = configSaveWorkItem else { return }
        item.cancel()
        configSaveWorkItem = nil
        config.save()
    }

    private func scheduleConfigSave() {
        configSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.configSaveWorkItem = nil
            self.config.save()
        }
        configSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    // MARK: - Instance CRUD

    public func addInstance(kind: OutputBackendKind = .wled) {
        let count = config.instances.count + 1
        let inst = LEDInstanceConfig(
            name: kind == .wled ? "WLED 灯带 #\(count)" : "Hyperion #\(count)",
            isEnabled: true,
            backendKind: kind
        )
        config.instances.append(inst)
        config.selectedInstanceID = inst.id
    }

    public func duplicateSelectedInstance() {
        guard let src = selectedInstance else { return }
        var copy = src
        copy.id = UUID()
        copy.name = "\(src.name) 副本"
        config.instances.append(copy)
        config.selectedInstanceID = copy.id
    }

    public func setInstanceEnabled(id: UUID, enabled: Bool) {
        guard let idx = config.instances.firstIndex(where: { $0.id == id }),
              config.instances[idx].isEnabled != enabled else { return }
        config.instances[idx].isEnabled = enabled
        if !config.instances.contains(where: \.isEnabled) { cancelPendingResume() }
        if !enabled && locatingInstanceID == id { stopStartLEDLocator() }
        if captureRequested {
            Task { [weak self] in
                guard let self, self.captureRequested else { return }
                if self.config.instances.contains(where: \.isEnabled) { await self.restartCapture() }
                else { await self.stopCapture() }
            }
        }
    }

    public func beginRenameInstance(_ inst: LEDInstanceConfig) {
        renameDraft = inst.name
        renamingInstanceID = inst.id
    }

    public func cancelRenameInstance() {
        renamingInstanceID = nil
        renameDraft = ""
    }

    public func commitRenameInstance() {
        guard let id = renamingInstanceID else { return }
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let idx = config.instances.firstIndex(where: { $0.id == id }) {
            config.instances[idx].name = trimmed
        }
        cancelRenameInstance()
    }

    public func removeInstance(id: UUID) {
        guard config.instances.count > 1 else { return }
        if locatingInstanceID == id {
            stopStartLEDLocator()
        }
        if renamingInstanceID == id {
            cancelRenameInstance()
        }
        let wasCapturing = captureRequested
        runtimeStates.removeValue(forKey: id)

        var nextConfig = config
        nextConfig.instances.removeAll { $0.id == id }
        if nextConfig.selectedInstanceID == id {
            nextConfig.selectedInstanceID = nextConfig.instances.first?.id
        }
        config = nextConfig
        if !config.instances.contains(where: \.isEnabled) { cancelPendingResume() }

        if wasCapturing {
            let stillHasEnabled = config.instances.contains(where: \.isEnabled)
            Task { [weak self] in
                guard let self, self.captureRequested else { return }
                if stillHasEnabled {
                    await self.restartCapture()
                } else {
                    await self.stopCapture()
                }
            }
        }
    }

    // MARK: - Add WLED Instance (LAN Discovery & Manual IP)

    public func presentAddWLEDSheet(autoScan: Bool = true) {
        manualWLEDHost = ""
        manualWLEDDDPPort = 4048
        manualWLEDHTTPPort = 80
        manualWLEDProbeResult = nil
        manualWLEDError = nil
        isProbingManualWLED = false
        isPresentingAddWLEDSheet = true
        if autoScan {
            startWLEDScan()
        }
    }

    public func dismissAddWLEDSheet() {
        discoveryTask?.cancel()
        discoveryTask = nil
        isScanningWLED = false
        isPresentingAddWLEDSheet = false
    }

    public func startWLEDScan() {
        discoveryTask?.cancel()
        discoveredWLEDDevices.removeAll()
        isScanningWLED = true
        discoveryTask = Task { [weak self] in
            await WLEDDiscoveryService.discover { [weak self] device in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let idx = self.discoveredWLEDDevices.firstIndex(where: { $0.host == device.host }) {
                        self.discoveredWLEDDevices[idx] = device
                    } else {
                        self.discoveredWLEDDevices.append(device)
                    }
                    self.discoveredWLEDDevices.sort { WLEDDiscoveryService.compareHosts($0.host, $1.host) }
                }
            }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.isScanningWLED = false
            }
        }
    }

    public func probeManualWLED() {
        let host = manualWLEDHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            manualWLEDProbeResult = nil
            manualWLEDError = "请输入 WLED 的 IP 地址或域名。"
            return
        }
        manualWLEDError = nil
        manualWLEDProbeResult = nil
        isProbingManualWLED = true
        let port = manualWLEDHTTPPort
        Task { [weak self] in
            let info = await WLEDDiscoveryService.probeHost(host: host, httpPort: port, timeout: 3.0)
            guard let self else { return }
            self.isProbingManualWLED = false
            if let info {
                self.manualWLEDProbeResult = info
                self.manualWLEDError = nil
            } else {
                self.manualWLEDError = "无法连接到 \(host):\(port)，请检查 IP、端口或是否在同一局域网。"
            }
        }
    }

    public func existingWLEDInstance(host: String, ddpPort: UInt16 = 4048) -> LEDInstanceConfig? {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return config.instances.first {
            $0.backendKind == .wled
                && $0.wled.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalized
                && $0.wled.ddpPort == ddpPort
        }
    }

    public func addWLEDInstance(from device: WLEDDiscoveredDevice) {
        let trimmedHost = device.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = existingWLEDInstance(host: trimmedHost, ddpPort: device.ddpPort) {
            manualWLEDError = "该 WLED 设备（\(trimmedHost):\(device.ddpPort)）已存在于「\(existing.name)」中，不能重复添加。"
            return
        }
        let count = config.instances.count + 1
        var layout = WLEDLayoutConfig()
        layout.blacklistStart = 0
        layout.blacklistCount = 0
        layout.leadingBlacklistCount = 0
        if device.ledCount > 0 {
            let n = min(4096, device.ledCount)
            layout.hardwareLEDCount = n
            let horizontal = Int(Double(n) * 0.3125)
            let vertical = Int(Double(n) * 0.1875)
            layout.topCount = horizontal
            layout.bottomCount = horizontal
            layout.rightCount = vertical
            layout.leftCount = n - 2 * horizontal - vertical
            layout.startOffset = 0
        }
        let inst = LEDInstanceConfig(
            name: device.name.isEmpty ? "WLED 灯带 #\(count)" : device.name,
            isEnabled: true,
            backendKind: .wled,
            wled: WLEDServerConfig(
                host: trimmedHost,
                ddpPort: device.ddpPort,
                httpPort: device.httpPort,
                layout: layout
            )
        )
        config.instances.append(inst)
        config.selectedInstanceID = inst.id
        dismissAddWLEDSheet()
        Task { [weak self] in
            guard let self else { return }
            if self.isCapturing {
                await self.restartCapture()
            } else {
                await self.startCapture()
            }
            await self.refreshDeviceInfo(for: inst.id)
        }
    }

    public func addManualWLEDInstance() {
        let host = manualWLEDHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            manualWLEDError = "请输入 WLED 的 IP 地址或域名。"
            return
        }
        if let probed = manualWLEDProbeResult {
            let device = WLEDDiscoveredDevice(
                host: host,
                name: probed.name,
                version: probed.version,
                ledCount: probed.ledCount,
                httpPort: manualWLEDHTTPPort,
                ddpPort: manualWLEDDDPPort,
                mac: probed.mac
            )
            addWLEDInstance(from: device)
            return
        }
        let count = config.instances.count + 1
        addWLEDInstance(from: WLEDDiscoveredDevice(
            host: host,
            name: "WLED 灯带 #\(count)",
            httpPort: manualWLEDHTTPPort,
            ddpPort: manualWLEDDDPPort
        ))
    }

    // MARK: - Config Export / Import

    public func exportConfig(to url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try config.exportJSONData()
            try data.write(to: url, options: .atomic)
            configBackupIsError = false
            configBackupMessage = "已导出配置：\(url.lastPathComponent)"
        } catch {
            configBackupIsError = true
            configBackupMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    public func importConfig(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try Data(contentsOf: url)
            let imported = try AppConfig.importJSONData(data)
            stopStartLEDLocator()
            config = imported
            configBackupIsError = false
            configBackupMessage = "已导入 \(imported.instances.count) 个实例的配置"
            if captureRequested {
                Task { await restartCapture() }
            } else if let selID = imported.selectedInstanceID {
                Task { await refreshDeviceInfo(for: selID) }
            }
        } catch {
            configBackupIsError = true
            configBackupMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Live parameter updates (无需重启 SCStream)

    private func pushLiveParametersToRunners() {
        if let locID = locatingInstanceID,
           let inst = config.instances.first(where: { $0.id == locID }),
           inst.backendKind == .wled,
           inst.wled.layout != lastSentLocatorLayout {
            sendCurrentLocatorFrame(togglePulse: false)
        }
        guard isCapturing, (try? config.validate()) != nil else { return }
        for inst in config.instances where inst.backendKind == .wled {
            guard let wledClient = runners[inst.id]?.wledClient,
                  let lease = wledLeases[inst.id],
                  lease.server.host == inst.wled.host,
                  lease.server.httpPort == inst.wled.httpPort,
                  lease.server.ddpPort == inst.wled.ddpPort,
                  lease.route.length == nil || lease.route.length == inst.wled.layout.outputLEDCount else { continue }
            let nextParams = PushedWLEDParams(
                layout: inst.wled.layout,
                calibration: inst.calibration,
                smoothing: inst.smoothing
            )
            if lastPushedWLEDParams[inst.id] == nextParams {
                continue
            }
            lastPushedWLEDParams[inst.id] = nextParams
            wledClient.updateLiveParameters(
                layout: nextParams.layout,
                calibration: nextParams.calibration,
                smoothing: nextParams.smoothing
            )
        }
    }

    // MARK: - Capture Lifecycle

    public func toggleCapture() {
        Task {
            if captureRequested || powerGate.pendingResume { await stopCapture() }
            else { await startCapture() }
        }
    }

    public func startCapture() async { await requestCapture(true) }
    public func stopCapture() async {
        cancelPendingResume()
        await requestCapture(false, power: config.powerPolicy.onStop)
    }
    public func restartCapture() async { await requestCapture(true) }

    /// 用户明确授权一次，仅针对点击时的实例及设备配置。
    public func takeOverWLEDAndStart(id: UUID) async {
        guard lifecycleTask == nil, isReadyToStart,
              state(for: id).needsWLEDLiveTakeover,
              let inst = config.instances.first(where: { $0.id == id && $0.isEnabled && $0.backendKind == .wled }) else { return }
        await requestCapture(true, takeover: (id: id, server: inst.wled))
    }

    /// 生命周期请求串行化。旧任务若发生 await 重入，不得覆盖新请求。
    private func requestCapture(_ running: Bool, automatic: Bool = false,
                                takeover: (id: UUID, server: WLEDServerConfig)? = nil,
                                power: WLEDReleasePower? = nil) async {
        guard !running || !isShuttingDown else { return }
        if running && !isReadyToStart {
            rememberPendingResume()
            // If state changed during reconfiguration, relinquish any active output now.
            await requestCapture(false, power: .turnOff)
            scheduleResumeIfReady()
            return
        }
        if running { cancelPendingResume() }
        let releasePower = power ?? (running && config.powerPolicy.onStop != .turnOff
                                    ? .restorePreviousPower : config.powerPolicy.onStop)
        requestedReleasePower = releasePower
        captureRequested = running
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        recoveryTask?.cancel()
        recoveryTask = nil
        displayWaitTask?.cancel()
        displayWaitTask = nil
        displayWaitMessage = nil
        if !automatic { recoveryDelay = 1 }
        let previous = lifecycleTask
        let writes = Array(manualWrites.values)
        let task = Task { @MainActor [weak self] in
            await previous?.value
            for write in writes { await write.value }
            guard let self, self.lifecycleGeneration == generation else { return }
            await self.stopCaptureInternal(power: releasePower, generation: generation, explicitStop: !running)
            guard self.lifecycleGeneration == generation, running, !self.isShuttingDown else { return }
            // A sleep or lock may have arrived while releasing the previous devices.
            guard self.isReadyToStart else {
                self.captureRequested = false
                self.rememberPendingResume()
                self.scheduleResumeIfReady()
                return
            }
            await self.startCaptureInternal(generation: generation, takeover: takeover)
        }
        lifecycleTask = task
        await task.value
        if lifecycleGeneration == generation { lifecycleTask = nil }
    }

    private func startCaptureInternal(generation: UInt64, takeover: (id: UUID, server: WLEDServerConfig)?) async {
        if wledLeases.isEmpty { globalError = nil }
        await restoreInterruptedSessions()
        guard lifecycleGeneration == generation else { return }
        do { try config.validate() } catch {
            globalError = error.localizedDescription
            captureRequested = false
            return
        }

        let enabledInstances = config.instances.filter(\.isEnabled)
        guard !enabledInstances.isEmpty else {
            globalError = "请至少启用一个输出实例。"
            captureRequested = false
            return
        }

        if enabledInstances.contains(where: { $0.capture.dynamicRange == .hdrPQ }),
           !ScreenCaptureManager.supportsHDRCapture {
            globalError = ScreenCaptureError.unsupportedHDR.localizedDescription
            captureRequested = false
            return
        }

        hasPermission = ScreenCaptureManager.hasScreenCapturePermission()
        guard hasPermission else {
            globalError = ScreenCaptureError.permissionDenied.localizedDescription
            onPermissionRequired?()
            captureRequested = false
            return
        }

        // Resolve each instance before acquiring any device. During login the first
        // ScreenCaptureKit enumeration can be empty, and numeric IDs can change.
        let snapshot = try? await ScreenCaptureManager.Snapshot()
        guard lifecycleGeneration == generation else { return }
        displays = snapshot?.displays ?? []
        let plan = CaptureDisplayPlan(instances: enabledInstances, displays: displays)
        guard let snapshot, !plan.targets.isEmpty else {
            waitForDisplays(plan.missing, generation: generation)
            return
        }

        statsLock.withLock {
            capturedCountWindow = 0
            sentCountByInstance.removeAll()
            droppedCountByInstance.removeAll()
            latestResolutionByInstance.removeAll()
            latestBorderByInstance.removeAll()
        }

        // 1. 启动各个实例的输出端
        var newRunners: [UUID: InstanceOutputRunner] = [:]
        var newPushedParams: [UUID: PushedWLEDParams] = [:]
        var groups: [StreamSignature: SharedStreamGroup] = [:]

        let syncOutputs = enabledInstances.filter { $0.backendKind == .wled }.count > 1
        for inst in enabledInstances {
            guard lifecycleGeneration == generation else { return }
            guard let resolvedID = plan.targets[inst.id]?.id else { continue }
            updateRuntime(id: inst.id) { $0.needsWLEDLiveTakeover = false }
            if inst.backendKind == .wled {
                // 不自动抢占其他实时控制器；未完成恢复的旧接管也不能覆盖。
                let unresolved = wledLeases.values.contains { lease in
                    lease.server.host.caseInsensitiveCompare(inst.wled.host) == .orderedSame &&
                    lease.server.httpPort == inst.wled.httpPort
                }
                if unresolved || wledLeases[inst.id] != nil {
                    updateRuntime(id: inst.id) { $0.lastError = "旧 WLED 状态尚未恢复，请检查设备网络。" }
                    continue
                }
                do {
                    let store = try openJournal()
                    guard store.records[inst.id] == nil, !store.records.values.contains(where: { $0.matches(inst.wled) }) else {
                        updateRuntime(id: inst.id) { $0.lastError = "上次接管尚未恢复，请在电源管理中处理。" }
                        continue
                    }
                    let explicitlyAuthorized = takeover?.id == inst.id && takeover?.server == inst.wled
                    let original = try await wledJSONClient.prepareRealtimeSnapshot(
                        config: inst.wled, allowTakeover: explicitlyAuthorized,
                        checkCurrent: {
                            guard self.lifecycleGeneration == generation,
                                  self.config.instances.contains(where: {
                                      $0.id == inst.id && $0.isEnabled && $0.backendKind == .wled && $0.wled == inst.wled
                                  }) else { throw CancellationError() }
                        }
                    )
                    guard lifecycleGeneration == generation else { return }
                    let route = try WLEDOutputRoute.resolve(inst.wled, original)
                    let record = WLEDRecoveryRecord(server: inst.wled, original: original)
                    if let mac = original.deviceID, store.records.values.contains(where: { $0.original.deviceID == mac }) {
                        throw WLEDRecoveryError.busy
                    }
                    try store.save(record, for: inst.id)
                    wledLeases[inst.id] = WLEDLease(record: record, route: route, server: inst.wled)
                    try await wledJSONClient.resumeLiveStream(config: inst.wled, disableUDPSync: original.udpSync != nil,
                                                             disableGroups: original.udpSync?.receiveGroups != nil)
                    guard lifecycleGeneration == generation else { return }
                } catch {
                    guard lifecycleGeneration == generation else { return }
                    updateRuntime(id: inst.id) {
                        $0.lastError = error.localizedDescription
                        $0.status = .failed(error.localizedDescription)
                        if let wledError = error as? WLEDJSONError {
                            switch wledError {
                            case .alreadyLive, .realtimeStillActive: $0.needsWLEDLiveTakeover = true
                            default: break
                            }
                        }
                    }
                    await releaseWLEDLease(id: inst.id)
                    continue
                }
            }
            let runner = InstanceOutputRunner(id: inst.id, backendKind: inst.backendKind)
            var rt = runtimeStates[inst.id] ?? InstanceRuntimeState()
            rt.lastError = nil
            rt.droppedFrames = 0
            rt.isPausedForOverride = false
            runtimeStates[inst.id] = rt

            switch inst.backendKind {
            case .wled:
                if let wledClient = runner.wledClient {
                    wledClient.onStatusChanged = { [weak self, weak runner] status in
                        Task { @MainActor in
                            guard let self, let runner, self.runners[inst.id] === runner else { return }
                            self.updateRuntime(id: inst.id) { $0.status = status }
                        }
                    }
                    wledClient.onFrameSent = { [weak self] in
                        self?.recordSentFrame(id: inst.id)
                    }
                    wledClient.start(
                        server: inst.wled,
                        calibration: inst.calibration,
                        smoothing: inst.smoothing,
                        route: wledLeases[inst.id]?.route ?? .init(),
                        clock: LEDOutputClock(synchronized: syncOutputs, delayMs: inst.wled.delayMs ?? 0)
                    )
                    newPushedParams[inst.id] = PushedWLEDParams(
                        layout: inst.wled.layout,
                        calibration: inst.calibration,
                        smoothing: inst.smoothing
                    )
                }
            case .hyperion:
                if let flatBufferClient = runner.flatBufferClient {
                    flatBufferClient.onStatusChanged = { [weak self, weak runner] status in
                        Task { @MainActor in
                            guard let self, let runner, self.runners[inst.id] === runner else { return }
                            self.updateRuntime(id: inst.id) { $0.status = status }
                        }
                    }
                    flatBufferClient.onFrameSent = { [weak self] in
                        self?.recordSentFrame(id: inst.id)
                    }
                    flatBufferClient.onFrameDropped = { [weak self] in
                        self?.recordDroppedFrame(id: inst.id)
                    }
                    flatBufferClient.start(config: inst.hyperion)
                }
            }

            newRunners[inst.id] = runner
            runners[inst.id] = runner

            // 按采集参数签名分组，共享同一路 SCStream
            let sig = StreamSignature(config: inst.capture, resolvedDisplayID: resolvedID)
            let group: SharedStreamGroup
            if let existing = groups[sig] {
                existing.memberInstanceIDs.append(inst.id)
                group = existing
            } else {
                let created = SharedStreamGroup(signature: sig, captureConfig: inst.capture)
                created.memberInstanceIDs = [inst.id]
                groups[sig] = created
                group = created
            }
            if let wledClient = runner.wledClient {
                group.wledRunners.append(wledClient)
            }
            if let flatBufferClient = runner.flatBufferClient {
                group.hyperionRunners.append(flatBufferClient)
                group.needsFullRGB = true
            }
        }

        self.runners = newRunners
        self.lastPushedWLEDParams = newPushedParams
        self.streamGroups = groups

        // 2. 启动所有去重后的共享采集流
        var startedCount = 0
        var failedIDs = [UUID]()
        for group in groups.values {
            guard lifecycleGeneration == generation else { return }
            let memberIDs = group.memberInstanceIDs
            group.captureManager.onFrame = { [weak self, weak group] pixelBuffer in
                guard let self, let group else { return }
                self.handleFrame(pixelBuffer: pixelBuffer, group: group, memberIDs: memberIDs)
            }
            group.captureManager.onError = { [weak self, weak group] error in
                Task { @MainActor in
                    guard let self, let group, self.streamGroups[group.signature] === group else { return }
                    if let captureError = error as? ScreenCaptureError, case .unexpectedFrameFormat = captureError {
                        self.globalError = captureError.localizedDescription
                        await self.stopCapture()
                    } else {
                        self.scheduleCaptureRecovery(reason: error.localizedDescription)
                    }
                }
            }
            group.captureManager.onDisplaysChanged = { [weak self, weak group] in
                Task { @MainActor in
                    guard let self, let group, self.streamGroups[group.signature] === group else { return }
                    self.scheduleCaptureRecovery(reason: "显示器配置变化，正在重新连接")
                }
            }

            do {
                try await group.captureManager.start(config: group.captureConfig, snapshot: snapshot,
                                                     resolvedID: group.signature.displayID)
                guard lifecycleGeneration == generation else { return }
                startedCount += 1
            } catch {
                globalError = error.localizedDescription
                failedIDs.append(contentsOf: memberIDs)
                for id in memberIDs {
                    updateRuntime(id: id) { $0.lastError = error.localizedDescription; $0.status = .failed(error.localizedDescription) }
                }
            }
        }

        guard lifecycleGeneration == generation else { return }

        // Only the first actual DDP frame may wake an off WLED. Its HTTP power bit is
        // updated after the receiver reports DDP active, avoiding the old preset flash.
        let captureFailedIDs = Set(failedIDs)
        let targets = enabledInstances.filter { inst in
            inst.backendKind == .wled && !captureFailedIDs.contains(inst.id)
                && runners[inst.id]?.wledClient != nil
        }
        let confirmations = await withTaskGroup(of: (UUID, String?, Bool).self,
                                               returning: [(UUID, String?, Bool)].self) { tasks in
            for inst in targets {
                guard let runner = runners[inst.id], let client = runner.wledClient else { continue }
                tasks.addTask { @MainActor [weak self] in
                    guard let self else { return (inst.id, "启动已取消", false) }
                    do {
                        try await self.wledJSONClient.confirmDDPAndEnablePower(
                            config: inst.wled,
                            sentFrame: { client.sentFrameEvidence() },
                            checkCurrent: {
                                guard self.lifecycleGeneration == generation, self.captureRequested,
                                      self.isReadyToStart, self.runners[inst.id] === runner,
                                      self.config.instances.contains(where: {
                                          $0.id == inst.id && $0.isEnabled && $0.backendKind == .wled && $0.wled == inst.wled
                                      }) else { throw CancellationError() }
                            }
                        )
                        return (inst.id, nil, false)
                    } catch {
                        let foreign: Bool
                        if let wledError = error as? WLEDJSONError, case .differentRealtimeSource = wledError { foreign = true }
                        else { foreign = false }
                        return (inst.id, error.localizedDescription, foreign)
                    }
                }
            }
            var results: [(UUID, String?, Bool)] = []
            for await result in tasks { results.append(result) }
            return results
        }

        guard lifecycleGeneration == generation else { return }
        var foreignSources = Set<UUID>()
        for (id, error, foreign) in confirmations {
            wledLeases[id]?.localIP = runners[id]?.wledClient?.sentFrameEvidence()?.localSourceIP
            if let error {
                failedIDs.append(id)
                if foreign { foreignSources.insert(id) }
                updateRuntime(id: id) {
                    $0.status = .failed(error)
                    $0.lastError = error
                    $0.needsWLEDLiveTakeover = foreign
                }
            }
        }

        // 不让任何确认失败的实例继续发送帧或占用设备。
        for id in failedIDs {
            guard lifecycleGeneration == generation else { return }
            if let runner = runners.removeValue(forKey: id) { await runner.stopAndWait() }
            if foreignSources.contains(id) {
                deferRecovery(id: id, reason: WLEDRecoveryError.active.localizedDescription)
            } else {
                await releaseWLEDLease(id: id)
            }
        }
        guard lifecycleGeneration == generation else { return }

        // All runners in a failed group are stopped before releasing the shared SCStream.
        // Never mutate the frozen capture-thread runner arrays while streaming.
        for group in Array(streamGroups.values) where group.memberInstanceIDs.allSatisfy({ runners[$0] == nil }) {
            streamGroups.removeValue(forKey: group.signature)
            await group.captureManager.stop()
        }
        guard lifecycleGeneration == generation else { return }
        startedCount = streamGroups.count
        activeStreamCount = startedCount
        isCapturing = startedCount > 0
        updateStatsTimerState()
        if !captureFailedIDs.isEmpty {
            scheduleCaptureRecovery(reason: globalError ?? "采集组启动失败")
        } else if startedCount == 0 {
            if enabledInstances.contains(where: { state(for: $0.id).needsWLEDLiveTakeover }) {
                globalError = "WLED 实时模式冲突，请停止其他实时源或手动接管。"
            } else {
                globalError = enabledInstances.compactMap { state(for: $0.id).lastError }.first
                    ?? "未能启动任何输出。请检查设备状态与网络。"
            }
            captureRequested = !plan.missing.isEmpty
        } else {
            if recoveryTask == nil { recoveryDelay = 1 }
            if !failedIDs.isEmpty { globalError = "部分 WLED 输出未确认实时接收，其他输出仍在运行。" }
            for inst in enabledInstances where runners[inst.id] != nil {
                Task { [weak self] in await self?.refreshDeviceInfo(for: inst.id) }
            }
        }
        if !plan.missing.isEmpty && recoveryTask == nil {
            waitForDisplays(plan.missing, generation: generation)
        }
    }

    private func waitForDisplays(_ ids: Set<UUID>, generation: UInt64) {
        guard !ids.isEmpty, captureRequested, lifecycleGeneration == generation else { return }
        let names = config.instances.filter { ids.contains($0.id) }.map(\.name).joined(separator: "、")
        displayWaitMessage = displays.isEmpty
            ? "正在等待系统提供可采集的显示器，将自动重试。"
            : "\(names) 正在等待目标显示器。可在「采集与黑边」重新选择。"
        for id in ids {
            updateRuntime(id: id) {
                $0.lastError = nil
                $0.needsWLEDLiveTakeover = false
                $0.status = .disconnected
            }
        }
        displayWaitTask = Task { @MainActor [weak self] in
            var seconds: UInt64 = 1
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
                catch { return }
                seconds = min(seconds * 2, 15)
                guard let self, self.lifecycleGeneration == generation, self.captureRequested,
                      !self.isShuttingDown else { return }
                guard ScreenCaptureManager.hasScreenCapturePermission() else {
                    self.hasPermission = false
                    self.displayWaitMessage = nil
                    self.captureRequested = self.isCapturing
                    self.globalError = ScreenCaptureError.permissionDenied.localizedDescription
                    return
                }
                guard let list = try? await ScreenCaptureManager.listDisplays() else { continue }
                guard !Task.isCancelled, self.lifecycleGeneration == generation, self.captureRequested else { return }
                if self.displays != list { self.displays = list }
                let plan = CaptureDisplayPlan(instances: self.config.instances, displays: list)
                guard ids.contains(where: { plan.targets[$0] != nil }) else { continue }
                self.displayWaitTask = nil
                await self.requestCapture(true, automatic: true)
                return
            }
        }
    }

    private func scheduleCaptureRecovery(reason: String) {
        guard captureRequested, !isShuttingDown, recoveryTask == nil else { return }
        globalError = reason
        // 故障后不要无限期维持旧色；串行停止并恢复接管状态，再退避重启。
        for runner in runners.values { runner.stop() }
        let delay = recoveryDelay
        recoveryDelay = min(15, recoveryDelay * 2)
        let generation = lifecycleGeneration
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.captureRequested, self.lifecycleGeneration == generation else { return }
            self.recoveryTask = nil
            await self.requestCapture(true, automatic: true, power: self.config.powerPolicy.onStop)
        }
    }

    private func finishWLEDRelease(id: UUID, issuedPower: WLEDReleasePower, generation: UInt64) {
        guard var lease = wledLeases[id] else { return }
        if !lease.yielded && issuedPower.requiresCorrection(to: requestedReleasePower, previous: lease.original.isOn,
                                          newerStop: lifecycleGeneration != generation && !captureRequested) {
            // An explicit stop/sleep/quit arrived while an older HTTP release was in flight.
            // The queued lifecycle request must still apply its final power state to this device.
            lease.pendingReleasePower = requestedReleasePower
            wledLeases[id] = lease
        } else {
            do {
                try openJournal().save(nil, for: id)
                wledLeases.removeValue(forKey: id)
            } catch {
                deferRecovery(id: id, reason: error.localizedDescription)
            }
        }
    }

    private func releaseWLEDLease(id: UUID, power: WLEDReleasePower = .restorePreviousPower) async {
        guard var lease = wledLeases[id] else { return }
        let generation = lifecycleGeneration
        let finalPower = lease.pendingReleasePower ?? power
        lease.pendingReleasePower = finalPower
        wledLeases[id] = lease
        do {
            try await lease.release(using: wledJSONClient, power: finalPower)
            finishWLEDRelease(id: id, issuedPower: finalPower, generation: generation)
        } catch let conflict as WLEDRecoveryError {
            deferRecovery(id: id, reason: conflict.localizedDescription)
        } catch {
            updateRuntime(id: id) { $0.lastError = "WLED 状态恢复失败：\(error.localizedDescription)" }
            globalError = "WLED \(lease.server.host) 状态恢复失败；再次停止或启动时将重试。"
        }
    }

    private func stopCaptureInternal(power: WLEDReleasePower, generation: UInt64, explicitStop: Bool) async {
        stopStartLEDLocator()
        for (id, runner) in runners {
            if let ip = runner.wledClient?.sentFrameEvidence()?.localSourceIP { wledLeases[id]?.localIP = ip }
        }
        let existingGroups = Array(streamGroups.values)
        let existingRunners = Array(runners.values)
        streamGroups.removeAll()
        runners.removeAll()
        lastPushedWLEDParams.removeAll()
        isCapturing = false
        activeStreamCount = 0
        captureFPS = 0
        // 先停输出，再释放设备，避免停止过程中继续覆盖原始状态。
        for runner in existingRunners { await runner.stopAndWait() }
        for group in existingGroups { await group.captureManager.stop() }

        for id in Array(wledLeases.keys) {
            if explicitStop || wledLeases[id]?.pendingReleasePower == nil {
                wledLeases[id]?.pendingReleasePower = power
            }
        }
        await withTaskGroup(of: Void.self) { group in
            for id in Array(wledLeases.keys) {
                group.addTask { @MainActor [weak self] in
                    await self?.releaseWLEDLease(id: id, power: power)
                }
            }
        }
        for id in runtimeStates.keys {
            runtimeStates[id]?.isPausedForOverride = false
            runtimeStates[id]?.sentFPS = 0
            runtimeStates[id]?.status = .disconnected
        }
        updateStatsTimerState()
    }

    /// 退出仅释放实际接管设备，按退出策略设置最终电源并恢复同步参数。
    public func shutdownAndTurnOffWLEDs() async {
        isShuttingDown = true
        cancelPendingResume()
        await requestCapture(false, power: config.powerPolicy.onQuit)
    }

    private func handleFrame(pixelBuffer: CVPixelBuffer, group: SharedStreamGroup, memberIDs: [UUID]) {
        let captured = DispatchTime.now().uptimeNanoseconds
        let hdr = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_ARGB2101010LEPacked
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let processor = group.imageProcessor
        let cfg = group.captureConfig

        func distribute(_ address: UnsafeRawPointer, _ stride: Int, exposure: Double? = nil) {
            let border: DetectedBorder
            if group.needsFullRGB {
                guard let frame = processor.processBGRA(baseAddress: address, srcWidth: width, srcHeight: height,
                    srcBytesPerRow: stride, dstWidth: width, dstHeight: height, blackBorder: cfg.blackBorder) else { return }
                border = frame.detectedBorder
                for client in group.hyperionRunners {
                    client.sendRawImage(rgbData: frame.rgbData, width: frame.width, height: frame.height)
                }
            } else {
                border = processor.detectActiveBorder(baseAddress: address, width: width, height: height,
                                                      bytesPerRow: stride, config: cfg, pqExposure: exposure)
            }
            let resolution = group.resolutionString(width: width, height: height, hdr: hdr)
            statsLock.withLock {
                capturedCountWindow += 1
                for id in memberIDs {
                    latestResolutionByInstance[id] = resolution
                    latestBorderByInstance[id] = border
                }
            }
            for client in group.wledRunners {
                client.submitLockedBGRABuffer(baseAddress: address, srcWidth: width, srcHeight: height,
                    bytesPerRow: stride, border: border, hdr: hdr && exposure == nil ? processor.hdrFloat : nil,
                    pqExposure: exposure, captured: captured)
            }
        }
        if hdr && !group.needsFullRGB && group.wledRunners.count == 1 {
            // Map only the samples read by the border scanner and LED edge rectangles.
            let gain = processor.pqExposure(base: base, width: width, height: height, stride: rowBytes,
                                             adaptive: cfg.adaptiveHDR == true)
            distribute(base, rowBytes, exposure: gain)
        } else if hdr {
            guard processor.prepareHDR(base: base, width: width, height: height, stride: rowBytes,
                    adaptive: cfg.adaptiveHDR == true, keepFloat: !group.wledRunners.isEmpty) else { return }
            processor.hdrBGRAScratch.withUnsafeBytes { buffer in
                if let address = buffer.baseAddress { distribute(address, width * 4) }
            }
        } else {
            distribute(base, rowBytes)
        }
    }

    private func updateRuntime(id: UUID, _ mutate: (inout InstanceRuntimeState) -> Void) {
        var rt = runtimeStates[id] ?? InstanceRuntimeState()
        mutate(&rt)
        runtimeStates[id] = rt
    }

    private func recordSentFrame(id: UUID) {
        statsLock.withLock {
            sentCountByInstance[id, default: 0] += 1
        }
    }

    private func recordDroppedFrame(id: UUID) {
        statsLock.withLock {
            droppedCountByInstance[id, default: 0] += 1
        }
    }

    private func updateStatsTimerState() {
        let shouldRun = isCapturing || isUIVisible
        if shouldRun {
            if statsTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.tickStatsTimer()
                    }
                }
                timer.tolerance = 0.2
                statsTimer = timer
            }
        } else {
            statsTimer?.invalidate()
            statsTimer = nil
        }
    }

    /// Lightweight status poll on the existing timer. Ignore old replies after
    /// manual input, reconfiguration or sleep, and never react to a timeout.
    private func checkWLEDOwnership() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isCapturing, lifecycleTask == nil, captureRequested, now >= nextWLEDCheck else { return }
        nextWLEDCheck = now + 4
        for (id, lease) in wledLeases {
            let source = activeSource(for: id)
            guard let client = runners[id]?.wledClient, manualWrites[id] == nil,
                  source == .screen || source == .locator || source == .manual,
                  checkingWLED.insert(id).inserted else { continue }
            let generation = lifecycleGeneration
            let revision = manualSequence[id]
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.checkingWLED.remove(id) }
                guard let current = try? await self.wledJSONClient.readRealtimeState(config: lease.server, compact: true),
                      self.lifecycleGeneration == generation, self.lifecycleTask == nil,
                      self.runners[id]?.wledClient === client, self.manualSequence[id] == revision,
                      self.manualWrites[id] == nil, self.activeSource(for: id) == source else { return }
                let changedRoute = (try? WLEDOutputRoute.resolve(lease.server, current)) != lease.route
                let ip = client.sentFrameEvidence()?.localSourceIP ?? lease.localIP
                var interruption: String?
                if source == .screen {
                    interruption = lease.record.interruption(current, localIP: ip)
                } else {
                    do {
                        try lease.record.verifyIdentity(current, requireID: false)
                        try lease.record.verifySource(current, allowDDP: true, localIP: ip)
                    } catch { interruption = error.localizedDescription }
                }
                guard let reason = changedRoute ? "WLED 分段或通道已改变，请检查布局并重新启动同步。" : interruption else { return }
                if source == .locator {
                    self.pausedBeforeLocator = true
                    self.stopStartLEDLocator()
                }
                client.setPaused(true)
                self.wledLeases[id]?.yielded = true
                self.wledLeases[id]?.resumeOnPower = !current.isOn
                self.updateRuntime(id: id) {
                    $0.isPausedForOverride = true
                    $0.lastError = reason
                }
                await self.refreshDeviceInfo(for: id)
            }
        }
    }

    private func tickStatsTimer() {
        checkWLEDOwnership()
        guard isUIVisible else {
            statsLock.withLock {
                capturedCountWindow = 0
                sentCountByInstance.removeAll(keepingCapacity: true)
            }
            return
        }

        let snap = statsLock.withLock {
            let cap = capturedCountWindow
            let sent = sentCountByInstance
            let dropped = droppedCountByInstance
            let res = latestResolutionByInstance
            let border = latestBorderByInstance
            capturedCountWindow = 0
            sentCountByInstance.removeAll(keepingCapacity: true)
            return (cap, sent, dropped, res, border)
        }

        captureFPS = Double(snap.0)
        hasPermission = ScreenCaptureManager.hasScreenCapturePermission()
        for inst in config.instances {
            var rt = runtimeStates[inst.id] ?? InstanceRuntimeState()
            rt.sentFPS = Double(snap.1[inst.id] ?? 0)
            let stats = runners[inst.id]?.wledClient?.measuredLatency()
            rt.latencyMedianMs = stats?.median
            rt.latencyP95Ms = stats?.p95
            rt.droppedFrames = snap.2[inst.id] ?? 0
            if let r = snap.3[inst.id] { rt.resolution = r }
            if let b = snap.4[inst.id] { rt.detectedBorder = b }
            runtimeStates[inst.id] = rt
        }
    }

    // MARK: - Power and user-presence lifecycle

    /// CoreGraphics session dictionary provides a supplementary check, not a public lock-state API.
    /// Distributed lock events are retained independently. Missing session information fails closed.
    private static func currentSession() -> (onConsole: Bool?, locked: Bool, available: Bool) {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return (nil, false, false)
        }
        let onConsole = (session["kCGSSessionOnConsoleKey"] as? NSNumber)?.boolValue
        let locked = (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
        return (onConsole, locked, true)
    }

    private static func inputCounters() -> [UInt32] {
        // Only event counts are read; no key content, event tap or Accessibility access.
        let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown,
                                    .rightMouseDown, .otherMouseDown, .scrollWheel]
        return types.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
    }

    private var isReadyToStart: Bool {
        let session = Self.currentSession()
        return powerGate.allInhibitorsCleared && session.available && session.onConsole != false
            && !session.locked && CGDisplayIsAsleep(CGMainDisplayID()) == 0
    }

    private func registerSleepWakeNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()
        for (name, event) in [
            (NSNotification.Name("com.apple.screenIsLocked"), CapturePowerGate.Event.lock(true)),
            (NSNotification.Name("com.apple.screenIsUnlocked"), CapturePowerGate.Event.lock(false))
        ] {
            dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.handlePowerEvent(event) }
            }
        }
        let events: [(Notification.Name, CapturePowerGate.Event)] = [
            (NSWorkspace.screensDidSleepNotification, .displaySleep(true)),
            (NSWorkspace.screensDidWakeNotification, .displaySleep(false)),
            (NSWorkspace.willSleepNotification, .systemSleep(true)),
            (NSWorkspace.didWakeNotification, .systemSleep(false)),
            (NSWorkspace.sessionDidResignActiveNotification, .inactiveSession(true)),
            (NSWorkspace.sessionDidBecomeActiveNotification, .inactiveSession(false))
        ]
        for (name, event) in events {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.handlePowerEvent(event) }
            }
        }
    }

    private func rememberPendingResume() {
        guard !isShuttingDown, config.powerPolicy.resumeAfterWake,
              config.instances.contains(where: \.isEnabled) else { return }
        powerGate.rememberResume(input: Self.inputCounters())
        isWaitingForResume = powerGate.pendingResume
    }

    private func cancelPendingResume() {
        resumeTask?.cancel()
        resumeTask = nil
        powerGate.cancelResume()
        isWaitingForResume = false
    }

    private func handlePowerEvent(_ event: CapturePowerGate.Event) async {
        guard !isShuttingDown else { return }
        powerGate.observe(event, input: Self.inputCounters())
        // Cancel a pending wake immediately if any inhibitor returns.
        resumeTask?.cancel()
        resumeTask = nil
        if powerGate.shouldSuspend(policy: config.powerPolicy) {
            if captureRequested { rememberPendingResume() }
            if captureRequested || isCapturing || locatingInstanceID != nil {
                await requestCapture(false, power: .turnOff)
            }
        }
        scheduleResumeIfReady()
    }

    private func scheduleResumeIfReady() {
        guard !isShuttingDown, powerGate.pendingResume, config.powerPolicy.resumeAfterWake,
              powerGate.allInhibitorsCleared, resumeTask == nil else { return }
        resumeTask = Task { @MainActor [weak self] in
            // A notification can wake the display without unlocking it or generating HID input.
            // Re-check after a short delay, and only poll while OS inhibitors are clear.
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
                guard let self, !Task.isCancelled, !self.isShuttingDown,
                      self.powerGate.pendingResume, self.config.powerPolicy.resumeAfterWake,
                      self.powerGate.allInhibitorsCleared else { return }
                let session = Self.currentSession()
                if self.powerGate.mayResume(
                    policy: self.config.powerPolicy,
                    sessionReady: session.available && session.onConsole != false && !session.locked,
                    displayReady: CGDisplayIsAsleep(CGMainDisplayID()) == 0,
                    input: Self.inputCounters()
                ) {
                    self.resumeTask = nil
                    self.cancelPendingResume()
                    await self.requestCapture(true)
                    return
                }
            }
        }
    }

    // MARK: - System Actions

    public func refreshDisplays() async {
        hasPermission = ScreenCaptureManager.hasScreenCapturePermission()
        guard hasPermission else { return }
        displays = (try? await ScreenCaptureManager.listDisplays()) ?? []
    }

    public func requestPermissionAndOpenSettings() {
        ScreenCaptureManager.requestScreenCapturePermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLoginManager.setEnabled(enabled)
            launchAtLogin = LaunchAtLoginManager.isEnabled
        } catch {
            globalError = "设置开机自启失败：\(error.localizedDescription)"
            launchAtLogin = LaunchAtLoginManager.isEnabled
        }
    }

    // MARK: - Device Control (WLED JSON API & Hyperion JSON-RPC)

    public func refreshDeviceInfo(for id: UUID) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        switch inst.backendKind {
        case .wled:
            do {
                let info = try await wledJSONClient.fetchDeviceInfo(config: inst.wled)
                updateRuntime(id: id) {
                    $0.wledInfo = info
                    if !$0.needsWLEDLiveTakeover && wledLeases[id]?.yielded != true { $0.lastError = nil }
                }
            } catch {
                updateRuntime(id: id) {
                    $0.lastError = error.localizedDescription
                }
            }
        case .hyperion:
            do {
                let info = try await hyperionJSONRPCClient.fetchServerInfo(config: inst.hyperion)
                updateRuntime(id: id) {
                    $0.hyperionInfo = info
                    $0.lastError = nil
                }
                if id == selectedInstance?.id, let adj = info.adjustment {
                    hyperionAdjustmentDraft = adj
                }
            } catch {
                updateRuntime(id: id) {
                    $0.lastError = error.localizedDescription
                }
            }
        }
    }

    private enum ManualCommand {
        case power(Bool), brightness(Int), effect(Int), color(Int, Int, Int), resume
    }

    /// Each device has an independent queue. Lifecycle changes invalidate queued
    /// work and drain the in-flight request before releasing the device.
    private func controlWLED(id: UUID, command: ManualCommand) async {
        guard lifecycleTask == nil, !isShuttingDown, isReadyToStart, activeSource(for: id) != .locator,
              let inst = config.instances.first(where: { $0.id == id && $0.backendKind == .wled }) else { return }
        let generation = lifecycleGeneration
        manualSequence[id, default: 0] &+= 1
        let sequence = manualSequence[id]
        let previous = manualWrites[id]
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.lifecycleGeneration == generation, !self.isShuttingDown,
                  self.config.instances.contains(where: { $0.id == id && $0.wled == inst.wled && $0.backendKind == .wled })
            else { return }
            if case .brightness = command, self.manualSequence[id] != sequence { return }
            await self.performWLEDCommand(command, id: id, server: inst.wled, generation: generation)
        }
        manualWrites[id] = task
        await task.value
        if manualSequence[id] == sequence { manualWrites[id] = nil }
    }

    private func performWLEDCommand(_ command: ManualCommand, id: UUID, server: WLEDServerConfig,
                                    generation: UInt64) async {
        let client = runners[id]?.wledClient
        let wasPaused = state(for: id).isPausedForOverride
        var pausedHere = false
        var resuming = false
        func checkCurrent() throws {
            guard generation == lifecycleGeneration, !isShuttingDown,
                  config.instances.contains(where: { $0.id == id && $0.wled == server && $0.backendKind == .wled })
            else { throw CancellationError() }
        }
        do {
            let store = try openJournal()
            let lease = wledLeases[id]
            guard lease?.pendingReleasePower == nil,
                  lease?.record.matches(server) ?? (store.records[id] == nil && !store.records.values.contains { $0.matches(server) })
            else { throw WLEDRecoveryError.busy }
            let current = try await wledJSONClient.readRealtimeState(config: server)
            try checkCurrent()
            if let lease {
                guard lease.server.segmentID == server.segmentID, lease.server.rgbw == server.rgbw,
                      try WLEDOutputRoute.resolve(lease.server, current) == lease.route else { throw WLEDOutputRoute.Failure.segment }
                try lease.record.verifyIdentity(current, requireID: false)
                try lease.record.verifySource(current, allowDDP: true,
                                              localIP: client?.sentFrameEvidence()?.localSourceIP ?? lease.localIP)
            } else {
                guard !current.wasLive else { throw WLEDRecoveryError.active }
                if let id = server.segmentID, current.segments?.contains(where: { $0.id == id }) != true {
                    throw WLEDOutputRoute.Failure.segment
                }
                if server.rgbw == true && current.rgbw != true { throw WLEDOutputRoute.Failure.white }
            }
            let action: ManualCommand
            if case .power(true) = command, lease?.resumeOnPower == true {
                action = .resume
            } else {
                action = command
            }
            switch action {
            case .resume:
                guard let client, let lease, isReadyToStart else {
                    updateRuntime(id: id) { $0.lastError = "请先开启屏幕同步。" }
                    return
                }
                guard wasPaused else { return }
                try await wledJSONClient.resumeLiveStream(config: server, disableUDPSync: false)
                try checkCurrent()
                if lease.record.usedEffect {
                    var restored = lease.record
                    restored.usedEffect = false
                    try store.save(restored, for: id)
                    wledLeases[id]?.record = restored
                }
                resuming = true
                await client.setPausedAndWait(false)
                try await wledJSONClient.confirmDDPAndEnablePower(config: server, sentFrame: { client.sentFrameEvidence() },
                    checkCurrent: {
                        try checkCurrent()
                        guard self.isReadyToStart, self.runners[id]?.wledClient === client else { throw CancellationError() }
                    })
                wledLeases[id]?.localIP = client.sentFrameEvidence()?.localSourceIP ?? lease.localIP
                wledLeases[id]?.resumeOnPower = false
                updateRuntime(id: id) { $0.isPausedForOverride = false }
            case .power(false), .effect, .color:
                if let client, !wasPaused {
                    pausedHere = true
                    await client.setPausedAndWait(true)
                    try checkCurrent()
                }
                if case .power(false) = command {
                    if client != nil {
                        try await wledJSONClient.setState(["live": false, "on": false, "tt": 0], config: server)
                        wledLeases[id]?.resumeOnPower = lease?.record.usedEffect == false
                    } else {
                        try await wledJSONClient.setPower(on: false, config: server)
                    }
                } else {
                    if var active = lease, !active.record.usedEffect {
                        active.record.usedEffect = true
                        try store.save(active.record, for: id)
                        wledLeases[id] = active
                    }
                    if case .effect(let effect) = command {
                        try await wledJSONClient.triggerEffect(effectID: effect, config: server, override: client != nil)
                    } else if case let .color(r, g, b) = command {
                        try await wledJSONClient.setSolidColor(r: r, g: g, b: b, config: server, override: client != nil)
                    }
                    wledLeases[id]?.resumeOnPower = false
                }
                updateRuntime(id: id) { $0.isPausedForOverride = client != nil }
            case .power(true):
                try await wledJSONClient.setPower(on: true, config: server)
            case .brightness(let brightness):
                try await wledJSONClient.setBrightness(brightness, config: server)
            }
            wledLeases[id]?.yielded = false
            if generation == lifecycleGeneration { await refreshDeviceInfo(for: id) }
        } catch {
            if resuming { await client?.setPausedAndWait(true) }
            if pausedHere && generation == lifecycleGeneration { client?.setPaused(false) }
            updateRuntime(id: id) { $0.lastError = error.localizedDescription }
        }
    }

    public func setWLEDPower(id: UUID, on: Bool) async {
        await controlWLED(id: id, command: .power(on))
    }

    public func setWLEDBrightness(id: UUID, brightness: Int) async {
        await controlWLED(id: id, command: .brightness(brightness))
    }

    public func triggerWLEDEffect(id: UUID, effectID: Int) async {
        await controlWLED(id: id, command: .effect(effectID))
    }

    public func setSolidColor(id: UUID, r: Int, g: Int, b: Int) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        if inst.backendKind == .wled {
            await controlWLED(id: id, command: .color(r, g, b))
        } else if let flat = runners[id]?.flatBufferClient {
            guard lifecycleTask == nil, isReadyToStart else { return }
            flat.holdColor([UInt8(clamping: r), UInt8(clamping: g), UInt8(clamping: b)])
            updateRuntime(id: id) { $0.isPausedForOverride = true }
        } else {
            do {
                try await hyperionJSONRPCClient.setColor(
                    r: r, g: g, b: b,
                    priority: inst.hyperion.priority,
                    config: inst.hyperion
                )
            } catch {
                updateRuntime(id: id) { $0.lastError = error.localizedDescription }
            }
        }
    }

    public func resumeLiveStream(id: UUID) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        if inst.backendKind == .wled {
            await controlWLED(id: id, command: .resume)
        } else if let flat = runners[id]?.flatBufferClient {
            guard lifecycleTask == nil, isReadyToStart else { return }
            flat.holdColor(nil)
            updateRuntime(id: id) { $0.isPausedForOverride = false }
        } else {
            do {
                try await hyperionJSONRPCClient.clearPriority(inst.hyperion.priority, config: inst.hyperion)
            } catch {
                updateRuntime(id: id) { $0.lastError = error.localizedDescription }
            }
        }
    }

    public func setHyperionComponent(id: UUID, component: String, enabled: Bool) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        do {
            try await hyperionJSONRPCClient.setComponentState(component: component, enabled: enabled, config: inst.hyperion)
            await refreshDeviceInfo(for: id)
        } catch {
            updateRuntime(id: id) { $0.lastError = error.localizedDescription }
        }
    }

    public func applyHyperionAdjustment(id: UUID, adjustment: HyperionAdjustment) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        do {
            try await hyperionJSONRPCClient.setAdjustment(adjustment, config: inst.hyperion)
            await refreshDeviceInfo(for: id)
        } catch {
            updateRuntime(id: id) { $0.lastError = error.localizedDescription }
        }
    }

    public func openWebUI(for id: UUID) {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        let url: URL? = inst.backendKind == .wled ? inst.wled.baseHTTPURL : inst.hyperion.webUIURL
        if let url {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Physical LED Locator (4-Edge Color Mapping + 4-Corner Wizard)

    /// 四角向导扫描范围：覆盖全部硬件灯珠，便于直接定位重叠前最后一颗并自动写入黑名单。
    public func cornerWizardRingCount(for layout: WLEDLayoutConfig) -> Int {
        max(4, layout.outputLEDCount)
    }

    public func toggleStartLEDLocator(for id: UUID) {
        if locatingInstanceID == id && locatorMode == .edges {
            stopStartLEDLocator()
        } else {
            startLocator(for: id, mode: .edges)
        }
    }

    public func toggleCornerWizard(for id: UUID) {
        if locatingInstanceID == id && locatorMode == .cornerWizard {
            stopStartLEDLocator()
        } else {
            cornerWizardError = nil
            if let inst = config.instances.first(where: { $0.id == id }) {
                let ring = cornerWizardRingCount(for: inst.wled.layout)
                cornerWizardCursor = max(0, min(ring - 1, cornerWizardCursor))
            }
            startLocator(for: id, mode: .cornerWizard)
        }
    }

    public func startStartLEDLocator(for id: UUID) {
        startLocator(for: id, mode: .edges)
    }

    private func startLocator(for id: UUID, mode: LEDLocatorMode) {
        guard lifecycleTask == nil, manualWrites[id] == nil, !isShuttingDown,
              pendingWLEDRecovery[id] == nil, wledLeases[id]?.yielded != true else { return }
        guard let inst = config.instances.first(where: { $0.id == id && $0.backendKind == .wled }),
              ![.suspended, .external].contains(activeSource(for: id)) else { return }
        if locatingInstanceID == id {
            beginLocator(for: id, mode: mode)
            return
        }
        let token = UUID()
        locatorRequest = token
        let generation = lifecycleGeneration
        Task { @MainActor in
            do {
                let store = try openJournal()
                let current = try await wledJSONClient.readRealtimeState(config: inst.wled)
                guard token == locatorRequest, generation == lifecycleGeneration, lifecycleTask == nil,
                      manualWrites[id] == nil, isReadyToStart,
                      config.instances.contains(where: { $0.id == id && $0.wled == inst.wled }) else { return }
                if let lease = wledLeases[id] {
                    guard lease.pendingReleasePower == nil, !lease.yielded, lease.record.matches(inst.wled) else { throw WLEDRecoveryError.busy }
                    try lease.record.verifyIdentity(current, requireID: false)
                    try lease.record.verifySource(current, allowDDP: true, localIP: lease.localIP)
                } else if current.wasLive || store.records.values.contains(where: { $0.matches(inst.wled) }) {
                    throw WLEDRecoveryError.active
                }
                let route = try WLEDOutputRoute.resolve(inst.wled, current)
                if let lease = wledLeases[id], route != lease.route { throw WLEDOutputRoute.Failure.segment }
                if locatingInstanceID != nil { stopStartLEDLocator() }
                locatorServer = inst.wled
                locatorRecord = WLEDRecoveryRecord(server: inst.wled, original: current)
                locatorRoute = route
                nextLocatorCheck = ProcessInfo.processInfo.systemUptime + 4
                beginLocator(for: id, mode: mode)
            } catch { updateRuntime(id: id) { $0.lastError = error.localizedDescription } }
        }
    }

    private func beginLocator(for id: UUID, mode: LEDLocatorMode) {
        if let prevID = locatingInstanceID, prevID != id {
            stopStartLEDLocator()
        }
        locatorTimer?.invalidate()
        locatorTimer = nil
        guard let inst = config.instances.first(where: { $0.id == id }), inst.backendKind == .wled else { return }
        if locatingInstanceID == nil { pausedBeforeLocator = state(for: id).isPausedForOverride }
        locatingInstanceID = id
        locatorMode = mode
        locatorPulseOn = true
        lastSentLocatorLayout = inst.wled.layout
        runners[id]?.wledClient?.setPaused(true)
        updateRuntime(id: id) { $0.isPausedForOverride = true }

        // 立即发一帧，并每 0.4s 维持一帧防止 WLED live timeout（同时让 #0 起点白灯脉冲）
        sendCurrentLocatorFrame(togglePulse: false)
        locatorTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendCurrentLocatorFrame(togglePulse: true)
            }
        }
    }

    private func sendCurrentLocatorFrame(togglePulse: Bool) {
        guard let id = locatingInstanceID,
              let cur = config.instances.first(where: { $0.id == id }),
              cur.backendKind == .wled else { return }
        guard let server = locatorServer, server.host == cur.wled.host, server.httpPort == cur.wled.httpPort,
              server.ddpPort == cur.wled.ddpPort, server.segmentID == cur.wled.segmentID,
              server.rgbw == cur.wled.rgbw, activeSource(for: id) == .locator else {
            stopStartLEDLocator()
            return
        }
        if runners[id] == nil, let record = locatorRecord, ProcessInfo.processInfo.systemUptime >= nextLocatorCheck {
            nextLocatorCheck = ProcessInfo.processInfo.systemUptime + 4
            let token = locatorRequest
            Task { @MainActor in
                do {
                    let state = try await wledJSONClient.readRealtimeState(config: server, compact: true)
                    try record.verifyIdentity(state, requireID: false)
                    try record.verifySource(state, allowDDP: true, localIP: nil)
                    guard try WLEDOutputRoute.resolve(server, state) == locatorRoute else { throw WLEDOutputRoute.Failure.segment }
                } catch {
                    guard token == locatorRequest, locatingInstanceID == id else { return }
                    stopStartLEDLocator()
                    updateRuntime(id: id) { $0.lastError = error.localizedDescription }
                }
            }
        }
        if togglePulse {
            locatorPulseOn.toggle()
        }
        let layout = cur.wled.layout
        lastSentLocatorLayout = layout
        let pattern: [UInt8]
        switch locatorMode {
        case .edges:
            pattern = WLEDDirectClient.buildEdgeLocatorPattern(layout: layout, pulseOn: locatorPulseOn)
        case .cornerWizard:
            let ring = cornerWizardRingCount(for: layout)
            let clamped = max(0, min(ring - 1, cornerWizardCursor))
            pattern = WLEDDirectClient.buildCursorLocatorPattern(
                outputLEDCount: max(ring, layout.outputLEDCount),
                cursorIndex: clamped
            )
        }
        if let wledClient = runners[id]?.wledClient {
            wledClient.sendRawPattern(pattern)
        } else {
            locatorSender.send(server: cur.wled, route: locatorRoute, rgbBytes: locatorRoute.pattern(pattern))
        }
    }

    public func recordCorner(_ corner: WLEDStartCorner, for id: UUID) {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        let ring = cornerWizardRingCount(for: inst.wled.layout)
        let clamped = max(0, min(ring - 1, cornerWizardCursor))
        cornerWizardCorners[corner] = clamped
        cornerWizardError = nil
    }

    public func recordActiveStart(for id: UUID) {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        let ring = cornerWizardRingCount(for: inst.wled.layout)
        cornerWizardActiveStart = max(0, min(ring - 1, cornerWizardCursor))
        cornerWizardError = nil
    }

    public func clearActiveStart() {
        cornerWizardActiveStart = nil
        cornerWizardError = nil
    }

    public func recordActiveEnd(for id: UUID) {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        let ring = cornerWizardRingCount(for: inst.wled.layout)
        cornerWizardActiveEnd = max(0, min(ring - 1, cornerWizardCursor))
        cornerWizardError = nil
    }

    public func clearActiveEnd() {
        cornerWizardActiveEnd = nil
        cornerWizardError = nil
    }

    public func resetCornerWizard() {
        cornerWizardCorners.removeAll()
        cornerWizardActiveStart = nil
        cornerWizardActiveEnd = nil
        cornerWizardError = nil
    }

    public func previewCornerWizardResult(for layout: WLEDLayoutConfig) -> Result<WLEDDDPProtocol.CornerCalibrationResult, WLEDDDPProtocol.CornerCalibrationError>? {
        guard let tl = cornerWizardCorners[.topLeft],
              let tr = cornerWizardCorners[.topRight],
              let br = cornerWizardCorners[.bottomRight],
              let bl = cornerWizardCorners[.bottomLeft] else {
            return nil
        }
        return WLEDDDPProtocol.computeLayoutFromCorners(
            topLeft: tl,
            topRight: tr,
            bottomRight: br,
            bottomLeft: bl,
            ringLEDCount: cornerWizardRingCount(for: layout),
            activeStart: cornerWizardActiveStart,
            activeEnd: cornerWizardActiveEnd
        )
    }

    public func applyCornerWizard(for id: UUID) {
        guard let idx = config.instances.firstIndex(where: { $0.id == id }) else { return }
        guard let result = previewCornerWizardResult(for: config.instances[idx].wled.layout) else {
            cornerWizardError = "请先依次记录全部 4 个角点。"
            return
        }
        switch result {
        case .success(let calc):
            config.instances[idx].wled.layout.topCount = calc.topCount
            config.instances[idx].wled.layout.rightCount = calc.rightCount
            config.instances[idx].wled.layout.bottomCount = calc.bottomCount
            config.instances[idx].wled.layout.leftCount = calc.leftCount
            config.instances[idx].wled.layout.startCorner = calc.startCorner
            config.instances[idx].wled.layout.clockwise = calc.clockwise
            config.instances[idx].wled.layout.startOffset = calc.startOffset
            config.instances[idx].wled.layout.hardwareLEDCount = calc.hardwareLEDCount
            config.instances[idx].wled.layout.leadingBlacklistCount = calc.leadingBlacklistCount
            config.instances[idx].wled.layout.blacklistStart = calc.blacklistStart
            config.instances[idx].wled.layout.blacklistCount = calc.blacklistCount
            cornerWizardError = nil
            // 应用后自动切换到四边分色模式，方便肉眼立即确认四角对齐
            startLocator(for: id, mode: .edges)
        case .failure(let err):
            cornerWizardError = err.localizedDescription
        }
    }

    public func stopStartLEDLocator() {
        locatorRequest = UUID()
        locatorServer = nil
        locatorRecord = nil
        locatorTimer?.invalidate()
        locatorTimer = nil
        locatorSender.close()
        lastSentLocatorLayout = nil
        cornerWizardError = nil
        if let id = locatingInstanceID {
            locatingInstanceID = nil
            if !pausedBeforeLocator { runners[id]?.wledClient?.setPaused(false) }
            updateRuntime(id: id) { $0.isPausedForOverride = pausedBeforeLocator }
            pausedBeforeLocator = false
        }
    }
}

