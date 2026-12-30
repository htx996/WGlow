import Foundation
import Combine
import AppKit
import CoreVideo
import CoreGraphics
import Network
import notify

public struct InstanceRuntimeState: Equatable, Sendable {
    public var stage = ""
    public var socketConnected = false
    public var status: ConnectionStatus = .disconnected
    public var isPausedForOverride: Bool = false
    public var wledInfo: WLEDDeviceInfo?
    public var hyperionInfo: HyperionServerInfo?
    public var lastError: String?
    public var needsWLEDLiveTakeover = false

    public init() {}
}

private struct StreamSignature: Hashable {
    var batch: UInt64 = 0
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
    var probeTask: Task<Void, Never>? // Main actor only.
    let imageProcessor: ImageProcessor
    var memberInstanceIDs: [UUID] = []
    var retired = Set<UUID>() // Main actor only.
    var captureConfig: CaptureConfig
    // 启动采集流后冻结的不可变输出列表，避免采集线程读取 @MainActor runners 字典
    var wledRunners: [WLEDDirectClient] = []
    var hyperionRunners: [HyperionFlatBufferClient] = []
    var needsFullRGB: Bool = false
    var shareMappedHDR = false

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
    public let diagnostics = DiagnosticsModel()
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
    @Published public private(set) var hasStartedWLEDScan = false
    @Published public var isScanningWLED = false
    @Published public var discoveredWLEDDevices: [WLEDDiscoveredDevice] = []
    @Published public var manualWLEDHost: String = "" {
        didSet {
            if manualWLEDHost != oldValue {
                probeTask?.cancel()
                isProbingManualWLED = false
                manualWLEDProbeResult = nil
                manualWLEDError = nil
            }
        }
    }
    @Published public var manualWLEDDDPPort: UInt16 = 4048
    @Published public var manualWLEDHTTPPort: UInt16 = 80 {
        didSet {
            if manualWLEDHTTPPort != oldValue {
                probeTask?.cancel()
                isProbingManualWLED = false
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
    private var probeTask: Task<Void, Never>?
    private var scanID = UUID()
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

        func release(using client: WLEDJSONClient, reader: WLEDJSONClient, power: WLEDReleasePower) async throws {
            if yielded {
                try await record.recover(read: { try await reader.readRealtimeState(config: server) },
                                         write: { try await client.setState($0, config: server) })
                return
            }
            let current = try await reader.readRealtimeState(config: server)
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
        } catch { globalError = error.wglowMessage }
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
        catch { globalError = error.wglowMessage; return }
        let pending = store.records.filter { wledLeases[$0.key] == nil }
        guard !pending.isEmpty else { return }
        recoveringWLED = true
        defer { recoveringWLED = false }
        await withTaskGroup(of: (UUID, String?).self) { tasks in
            for (id, record) in pending {
                tasks.addTask { [wledJSONClient, reader = stateReader] in
                    for attempt in 0...1 {
                        do {
                            try await record.recover(
                                read: { try await reader.readRealtimeState(config: record.server) },
                                write: { try await wledJSONClient.setState($0, config: record.server) }
                            )
                            return (id, nil)
                        } catch WLEDRecoveryError.active where attempt == 0 {
                            // Allow a recently interrupted DDP sender to expire naturally.
                            try? await Task.sleep(nanoseconds: 2_600_000_000)
                        } catch { return (id, error.wglowMessage) }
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
                    } catch { pendingWLEDRecovery[id] = error.wglowMessage }
                }
            }
        }
    }

    private var wledLeases: [UUID: WLEDLease] = [:]
    private var lifecycleTask: Task<Void, Never>?
    @Published public private(set) var captureRequested = false
    @Published public private(set) var displayWaitMessage: String?
    private var batch: UInt64 = 0
    private var retryIDs = Set<UUID>()
    private var offlineIDs = Set<UUID>()
    private var observations = [UUID:DeviceObservation]()
    private var notifications = [UUID:WLEDNotifications]()
    private var networkChanges: NetworkChanges?
    private var health = HealthLog()
    private var lastSearch = [UUID:Double]()
    private var needsCheck = Set<UUID>()
    private var externalIdleSince = [UUID:Double]()
    private var awaitingExternal = Set<UUID>()

    @Published public private(set) var calibrationReport = ""
    @Published public private(set) var calibrating = false

    // Seven round trips, median to reject stalls. WLED has no optical timestamps.
    public func calibrateNetwork() async {
        guard !calibrating else { return }
        let candidates = config.instances.filter { $0.isEnabled && $0.backendKind == .wled }
        guard candidates.count > 1 else { calibrationReport = "请启用至少两台 WLED。"; return }
        calibrating = true
        defer { calibrating = false }
        calibrationReport = "测量网络往返延迟…"
        let generation = lifecycleGeneration
        var estimates = [UUID:Double]()
        await withTaskGroup(of: (UUID,Double?).self) { group in
            for instance in candidates {
                group.addTask { [wledJSONClient] in
                    var times = [Double]()
                    for _ in 0..<7 {
                        let t = ProcessInfo.processInfo.systemUptime
                        guard (try? await wledJSONClient.readRealtimeState(config: instance.wled, compact: true)) != nil else {
                            return (instance.id, nil)
                        }
                        times.append((ProcessInfo.processInfo.systemUptime - t) * 500)
                        try? await Task.sleep(nanoseconds: 120_000_000)
                    }
                    return (instance.id, times.sorted()[3])
                }
            }
            for await (id, time) in group { estimates[id] = time }
        }
        guard generation == lifecycleGeneration, !isShuttingDown, estimates.count == candidates.count,
              config.instances.filter({ $0.isEnabled && $0.backendKind == .wled }) == candidates,
              let slowest = estimates.values.max() else {
            calibrationReport = "设备无响应或配置发生变化，已保留原延迟。"
            return
        }
        var updated = config
        for i in updated.instances.indices {
            if let estimate = estimates[updated.instances[i].id] {
                updated.instances[i].wled.delayMs = min(500, Int((slowest-estimate).rounded()))
            }
        }
        config = updated
        calibrationReport = "已按往返时间中位数的一半估算补偿。重启采集后生效。"
    }

    func diagnosticReport() -> String {
        health.report + config.instances.enumerated().map { index, item in
            var line = "output \(index + 1) enabled=\(item.isEnabled) ws=\(state(for: item.id).socketConnected)"
            if let live = diagnostics.outputs[item.id] {
                line += String(format: " fps=%.1f drops=%d", live.sentFPS, live.droppedFrames)
            }
            if let test = diagnostics.results[item.id] { line += "\ntest \(index + 1) " + test.report }
            return line
        }.joined(separator: "\n")
    }

    public func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "WGlow-diagnostics.txt"
        let report = diagnosticReport()
        if panel.runModal() == .OK, let url = panel.url {
            do { try report.write(to: url, atomically: true, encoding: .utf8) }
            catch { globalError = "无法导出诊断文件。" }
        }
    }
    private var lifecycleGeneration: UInt64 = 0
    private var requestedReleasePower: WLEDReleasePower = .turnOff
    private var recoveryTask: Task<Void, Never>?
    private var recoveryDelay: TimeInterval = 1

    private let counters = FrameCounters()
    private var previousStats: FrameSnapshot?
    private var performanceStart: FrameSnapshot?
    private var performanceTask: Task<Void, Never>?

    private var statsTimer: Timer?
    private var powerGate = CapturePowerGate()
    private var unlockToken: Int32?
    private var wakeRecovery: WakeRecovery?
    private var wakeReader: WLEDJSONClient?
    private var stateReader: WLEDJSONClient {
        guard let wakeReader, wakeRecovery?.fastRead(at: ProcessInfo.processInfo.systemUptime) == true else {
            return wledJSONClient
        }
        return wakeReader
    }
    private var resumeTask: Task<Void, Never>?
    private var isShuttingDown = false

    public convenience init() {
        self.init(config: AppConfig.load(), recoveryStore: nil)
    }

    init(config: AppConfig, recoveryStore: WLEDRecoveryStore?) {
        self.config = config
        self.journal = recoveryStore
        self.selectedSettingsTab = config.needsSetup ? 0 : 4
        if self.config.selectedInstanceID == nil {
            self.config.selectedInstanceID = self.config.instances.first?.id
        }
        registerSleepWakeNotifications()
        networkChanges = NetworkChanges { [weak self] in
            guard let self, self.captureRequested else { return }
            self.health.add(.pathChanged)
            self.nextWLEDCheck = 0
            self.checkWLEDOwnership()
            if self.recoveryTask != nil {
                self.recoveryTask?.cancel()
                self.recoveryTask = nil
                self.recoveryDelay = 1
                self.scheduleRetry()
            }
        }
        // Seed available state on launch; lock notification remains latched until explicit unlock.
        let session = Self.currentSession()
        powerGate.observe(.lock(session.locked), input: [])
        if session.onConsole == false { powerGate.observe(.inactiveSession(true), input: []) }
        powerGate.observe(.displaySleep(CGDisplayIsAsleep(CGMainDisplayID()) != 0), input: [])
        diagnostics.visibilityChanged = { [weak self] _ in self?.updateStatsTimerState() }
        updateStatsTimerState()
    }

    /// 由 AppDelegate 在回调绑定完成后调用，确保启动自动运行及权限弹窗顺序正确。
    public func handleAppLaunched() {
        let generation = lifecycleGeneration
        Task { [weak self] in
            guard let self else { return }
            guard self.lifecycleGeneration == generation else { return }
            if self.config.autoStartCaptureOnLaunch && !self.config.needsSetup {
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

    public func canResumeSync(for id: UUID) -> Bool {
        guard isCapturing, locatingInstanceID != id,
              let runner = runners[id], state(for: id).isPausedForOverride else { return false }
        return runner.wledClient != nil || runner.flatBufferClient != nil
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

    public func finishSetup() {
        guard !config.instances.isEmpty, config.setupPending == true else { return }
        config.setupPending = nil
        flushConfigSave()
    }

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
        guard config.instances.count > 1, config.instances.contains(where: { $0.id == id }) else { return }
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
        hasStartedWLEDScan = false
        discoveredWLEDDevices.removeAll()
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
        scanID = UUID()
        probeTask?.cancel()
        probeTask = nil
        isProbingManualWLED = false
        isScanningWLED = false
        isPresentingAddWLEDSheet = false
    }

    public func startWLEDScan() {
        hasStartedWLEDScan = true
        discoveryTask?.cancel()
        discoveredWLEDDevices.removeAll()
        isScanningWLED = true
        let token = UUID()
        scanID = token
        discoveryTask = Task { [weak self] in
            await WLEDDiscoveryService.discover { [weak self] device in
                Task { @MainActor [weak self] in
                    guard let self, self.scanID == token else { return }
                    if let idx = self.discoveredWLEDDevices.firstIndex(where: { $0.host == device.host }) {
                        self.discoveredWLEDDevices[idx] = device
                    } else {
                        self.discoveredWLEDDevices.append(device)
                    }
                    self.discoveredWLEDDevices.sort { WLEDDiscoveryService.compareHosts($0.host, $1.host) }
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.scanID == token, !Task.isCancelled else { return }
                self.isScanningWLED = false
            }
        }
    }

    public func probeManualWLED(addOnSuccess: Bool = false) {
        let host = manualWLEDHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            manualWLEDProbeResult = nil
            manualWLEDError = "请输入 WLED 的 IP 地址或域名。"
            return
        }
        manualWLEDError = nil
        manualWLEDProbeResult = nil
        isProbingManualWLED = true
        guard WLEDServerConfig.isValidHost(host) else {
            isProbingManualWLED = false
            manualWLEDError = "请填写 IP 地址或域名，端口请单独填写。"
            return
        }
        let port = manualWLEDHTTPPort
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            let info = await WLEDDiscoveryService.probeHost(host: host, httpPort: port, timeout: 3.0)
            guard let self, !Task.isCancelled else { return }
            self.isProbingManualWLED = false
            if let info {
                self.manualWLEDProbeResult = info
                self.manualWLEDError = nil
                if addOnSuccess { self.addManualWLEDInstance() }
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
        guard WLEDServerConfig.isValidHost(trimmedHost) else {
            manualWLEDError = "请填写有效的 IP 地址或域名，端口请单独填写。"
            return
        }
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
        var next = config
        next.instances.append(inst)
        next.selectedInstanceID = inst.id
        do { try next.validate() } catch {
            manualWLEDError = error.wglowMessage
            return
        }
        config = next
        flushConfigSave()
        dismissAddWLEDSheet()
        Task { [weak self] in
            guard let self else { return }
            if self.isCapturing && self.captureRequested {
                await self.restartCapture()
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
        if config.instances.isEmpty {
            probeManualWLED(addOnSuccess: true)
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
            configBackupMessage = "导出失败：\(error.wglowMessage)"
        }
    }

    public func importConfig(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try Data(contentsOf: url)
            var imported = try AppConfig.importJSONData(data)
            if config.needsSetup { imported.setupPending = true }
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
            configBackupMessage = "导入失败：\(error.wglowMessage)"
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
    private func requestCapture(_ running: Bool,
                                takeover: (id: UUID, server: WLEDServerConfig)? = nil,
                                power: WLEDReleasePower? = nil, afterWake: Bool = false) async {
        guard !running || !isShuttingDown else { return }
        if running && !isReadyToStart {
            rememberPendingResume()
            // If state changed during reconfiguration, relinquish any active output now.
            await requestCapture(false, power: .turnOff)
            scheduleResumeIfReady()
            return
        }
        if running { cancelPendingResume() }
        // This session is used only for probes, never for device writes or normal ownership checks.
        wakeReader?.cancelPendingReads()
        wakeReader = afterWake ? WLEDJSONClient(timeout: 1) : nil
        wakeRecovery = afterWake ? WakeRecovery(startedAt: ProcessInfo.processInfo.systemUptime) : nil
        let releasePower = power ?? (running ? .restorePreviousPower : config.powerPolicy.onStop)
        requestedReleasePower = releasePower
        captureRequested = running
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        recoveryTask?.cancel()
        recoveryTask = nil
        retryIDs.removeAll()
        offlineIDs.removeAll()
        externalIdleSince.removeAll()
        awaitingExternal.removeAll()
        health.add(running ? .start : .stop)
        displayWaitMessage = nil
        recoveryDelay = 1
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

    private func startCaptureInternal(generation: UInt64, takeover: (id: UUID, server: WLEDServerConfig)?,
                                      wanted: Set<UUID> = []) async {
        let incremental = !wanted.isEmpty
        batch &+= 1
        if incremental {
            for id in wanted where offlineIDs.contains(id) {
                await repairAddress(id, generation: generation)
                guard lifecycleGeneration == generation else { return }
            }
        }
        globalError = nil
        displayWaitMessage = nil
        await restoreInterruptedSessions()
        guard lifecycleGeneration == generation else { return }
        do { try config.validate() } catch {
            globalError = error.wglowMessage
            captureRequested = false
            return
        }

        let enabledInstances = config.instances.filter { $0.isEnabled && runners[$0.id] == nil && (!incremental || wanted.contains($0.id)) }
        guard !enabledInstances.isEmpty else {
            if incremental { captureRequested = !runners.isEmpty; return }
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

        refreshCapturePermission()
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
        let availableDisplays = snapshot?.displays ?? []
        if displays != availableDisplays { displays = availableDisplays }
        let plan = CaptureDisplayPlan(instances: config.instances, displays: displays)
        let missing = plan.missing.intersection(enabledInstances.map(\.id))
        guard let snapshot, missing.count < enabledInstances.count else {
            waitForDisplays(missing, generation: generation)
            scheduleRetry()
            return
        }

        if !incremental { counters.reset(collecting: false, clearDrops: true) }

        // 1. 启动各个实例的输出端
        var newPushedParams: [UUID: PushedWLEDParams] = [:]
        var groups: [StreamSignature: SharedStreamGroup] = [:]

        let syncOutputs = config.instances.filter { $0.isEnabled && $0.backendKind == .wled }.count > 1
        for inst in enabledInstances {
            guard lifecycleGeneration == generation else { return }
            guard let resolvedID = plan.targets[inst.id]?.id else { continue }
            health.add(.connecting, inst.id)
            updateRuntime(id: inst.id) { $0.needsWLEDLiveTakeover = false; $0.stage = "正在连接" }
            if inst.backendKind == .wled {
                // 不自动抢占其他实时控制器；未完成恢复的旧接管也不能覆盖。
                let unresolved = wledLeases.values.contains { lease in
                    lease.server.host.caseInsensitiveCompare(inst.wled.host) == .orderedSame &&
                    lease.server.httpPort == inst.wled.httpPort
                }
                if unresolved || wledLeases[inst.id] != nil {
                    offlineIDs.insert(inst.id)
                    retryIDs.insert(inst.id)
                    updateRuntime(id: inst.id) { $0.lastError = "旧 WLED 状态尚未恢复，请检查设备网络。" }
                    continue
                }
                do {
                    let store = try openJournal()
                    guard store.records[inst.id] == nil, !store.records.values.contains(where: { $0.matches(inst.wled) }) else {
                        offlineIDs.insert(inst.id)
                        retryIDs.insert(inst.id)
                        updateRuntime(id: inst.id) { $0.lastError = "上次接管尚未恢复，请在电源管理中处理。" }
                        continue
                    }
                    let explicitlyAuthorized = takeover?.id == inst.id && takeover?.server == inst.wled
                    let reader = explicitlyAuthorized ? wledJSONClient : stateReader
                    let original = try await reader.prepareRealtimeSnapshot(
                        config: inst.wled, allowTakeover: explicitlyAuthorized,
                        retryWakeTimeout: !incremental && reader === wakeReader,
                        checkCurrent: {
                            guard self.lifecycleGeneration == generation, self.isReadyToStart,
                                  self.config.instances.contains(where: {
                                      $0.id == inst.id && $0.isEnabled && $0.backendKind == .wled && $0.wled == inst.wled
                                  }) else { throw CancellationError() }
                        }
                    )
                    guard lifecycleGeneration == generation else { return }
                    guard isReadyToStart else {
                        retryIDs.insert(inst.id)
                        continue
                    }
                    if awaitingExternal.contains(inst.id) {
                        let now = ProcessInfo.processInfo.systemUptime
                        if !original.isOn || (original.liveOverride ?? 0) != 0 { externalIdleSince[inst.id] = nil }
                        else if externalIdleSince[inst.id] == nil { externalIdleSince[inst.id] = now }
                        guard policy(inst.id).canResume(external: true, since: externalIdleSince[inst.id],
                                                       now: now, state: original) else {
                            updateRuntime(id: inst.id) { $0.stage = "等待外部控制结束"; $0.lastError = nil }
                            if policy(inst.id).externalSeconds > 0 { retryIDs.insert(inst.id) }
                            continue
                        }
                        awaitingExternal.remove(inst.id)
                    }
                    let route = try WLEDOutputRoute.resolve(inst.wled, original)
                    observations[inst.id] = DeviceObservation(prior: original)
                    offlineIDs.remove(inst.id)
                    let record = WLEDRecoveryRecord(server: inst.wled, original: original)
                    if let mac = original.deviceID, store.records.values.contains(where: { $0.original.deviceID == mac }) {
                        throw WLEDRecoveryError.busy
                    }
                    try store.save(record, for: inst.id)
                    var pinned = inst.wled
                    pinned.deviceID = original.deviceID
                    wledLeases[inst.id] = WLEDLease(record: record, route: route, server: pinned)
                    try await wledJSONClient.resumeLiveStream(config: inst.wled, disableUDPSync: original.udpSync != nil,
                                                             disableGroups: original.udpSync?.receiveGroups != nil)
                    guard lifecycleGeneration == generation else { return }
                } catch {
                    guard lifecycleGeneration == generation else { return }
                    updateRuntime(id: inst.id) {
                        $0.lastError = error.wglowMessage
                        $0.status = .failed(error.wglowMessage)
                        if let wledError = error as? WLEDJSONError {
                            switch wledError {
                            case .alreadyLive, .realtimeStillActive: $0.needsWLEDLiveTakeover = true
                            default: break
                            }
                        }
                    }
                    if state(for: inst.id).needsWLEDLiveTakeover {
                        awaitingExternal.insert(inst.id)
                        externalIdleSince[inst.id] = nil
                    }
                    health.add(error is WLEDRecoveryError ? .identityRejected : .failed, inst.id, value: (error as NSError).code)
                    if !(error is WLEDOutputRoute.Failure) && !(error is CancellationError) &&
                       (!state(for: inst.id).needsWLEDLiveTakeover || (inst.wled.policy?.externalSeconds ?? 0) > 0) {
                        retryIDs.insert(inst.id)
                        offlineIDs.insert(inst.id)
                    }
                    await releaseWLEDLease(id: inst.id)
                    continue
                }
            }
            let runner = InstanceOutputRunner(id: inst.id, backendKind: inst.backendKind)
            var rt = runtimeStates[inst.id] ?? InstanceRuntimeState()
            rt.lastError = nil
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
                    flatBufferClient.onFrameSent = { [counters, id = inst.id] in counters.sent(id) }
                    flatBufferClient.onFrameDropped = { [counters, id = inst.id] in counters.dropped(id) }
                    flatBufferClient.start(config: inst.hyperion)
                }
            }

            updateRuntime(id: inst.id) { $0.stage = "等待采集首帧" }
            runners[inst.id] = runner

            // 按采集参数签名分组，共享同一路 SCStream
            var sig = StreamSignature(config: inst.capture, resolvedDisplayID: resolvedID)
            sig.batch = batch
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
                // Several segments may read the same pixels (including the entire screen).
                // Keep the shared conversion in automatic mode for those configurations.
                if inst.capture.dynamicRange == .automatic, let route = wledLeases[inst.id]?.route,
                   route.spans.count(where: { $0.profile.region != .solid }) > 1 {
                    group.shareMappedHDR = true
                }
            }
            if let flatBufferClient = runner.flatBufferClient {
                group.hyperionRunners.append(flatBufferClient)
                group.needsFullRGB = true
            }
        }

        lastPushedWLEDParams.merge(newPushedParams) { _, new in new }
        streamGroups.merge(groups) { _, new in new }

        // 2. 启动所有去重后的共享采集流
        var startedCount = 0
        var failedIDs = [UUID]()
        for group in groups.values {
            guard lifecycleGeneration == generation else { return }
            bindCaptureCallbacks(group)

            do {
                try await group.captureManager.start(config: group.captureConfig, snapshot: snapshot,
                                                     resolvedID: group.signature.displayID)
                guard lifecycleGeneration == generation else { return }
                startedCount += 1
            } catch {
                globalError = error.wglowMessage
                failedIDs.append(contentsOf: group.memberInstanceIDs)
                for id in group.memberInstanceIDs {
                    updateRuntime(id: id) { $0.lastError = error.wglowMessage; $0.status = .failed(error.wglowMessage) }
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
        for inst in targets {
            health.add(.awaitingDDP, inst.id)
            updateRuntime(id: inst.id) { $0.stage = "等待 DDP 确认" }
        }
        let confirmations = await withTaskGroup(of: (UUID, String?, Bool).self,
                                               returning: [(UUID, String?, Bool)].self) { tasks in
            for inst in targets {
                guard let runner = runners[inst.id], let client = runner.wledClient else { continue }
                var verified = inst.wled
                verified.deviceID = wledLeases[inst.id]?.original.deviceID
                let receiver = verified
                let canWake = wledLeases[inst.id]?.original.isOn == false
                tasks.addTask { @MainActor [weak self] in
                    guard let self else { return (inst.id, "启动已取消", false) }
                    do {
                        try await self.wledJSONClient.confirmDDPAndEnablePower(
                            config: receiver, allowPowerOn: canWake,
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
                        switch error as? WLEDJSONError {
                        case .differentRealtimeSource, .externalOff: foreign = true
                        default: foreign = false
                        }
                        return (inst.id, error.wglowMessage, foreign)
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
            if error == nil {
                health.add(.ddpConfirmed, id)
                if let mac = wledLeases[id]?.original.deviceID,
                   let i = config.instances.firstIndex(where: { $0.id == id && wledLeases[id]?.record.matches($0.wled) == true }),
                   config.instances[i].wled.deviceID == nil {
                    config.instances[i].wled.deviceID = mac
                }
                watchDevice(id)
            }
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
            for group in groups.values where group.memberInstanceIDs.contains(id) { group.retired.insert(id) }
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
        for group in Array(streamGroups.values) where group.memberInstanceIDs.allSatisfy({ group.retired.contains($0) || runners[$0] == nil }) {
            streamGroups.removeValue(forKey: group.signature)
            group.probeTask?.cancel()
            await group.captureManager.stop()
        }
        guard lifecycleGeneration == generation else { return }
        startedCount = streamGroups.count
        activeStreamCount = startedCount
        isCapturing = startedCount > 0
        if isCapturing { finishSetup() }
        updateStatsTimerState()
        retryIDs.formUnion(Set(failedIDs).subtracting(foreignSources))
        if !missing.isEmpty { waitForDisplays(missing, generation: generation) }
        for inst in enabledInstances where runners[inst.id] != nil {
            if !retryIDs.contains(inst.id) {
                updateRuntime(id: inst.id) { $0.stage = "同步中" }
            }
            Task { [weak self] in await self?.refreshDeviceInfo(for: inst.id) }
        }
        if retryIDs.isEmpty {
            wakeRecovery = nil
            wakeReader = nil
            recoveryDelay = 1
            if !isCapturing {
                captureRequested = false
                globalError = enabledInstances.compactMap { state(for: $0.id).lastError }.first
            }
        }
        scheduleRetry()
    }

    private func bindCaptureCallbacks(_ group: SharedStreamGroup) {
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
                    self.invalidate(group, reason: captureError.localizedDescription)
                } else {
                    self.invalidate(group, reason: error.wglowMessage)
                }
            }
        }
        group.captureManager.onDisplaysChanged = { [weak self, weak group] in
            Task { @MainActor in
                guard let self, let group, self.streamGroups[group.signature] === group else { return }
                let snapshot = try? await ScreenCaptureManager.listDisplays()
                guard self.streamGroups[group.signature] === group else { return }
                let plan = CaptureDisplayPlan(instances: self.config.instances, displays: snapshot ?? [])
                guard group.memberInstanceIDs.contains(where: {
                    !group.retired.contains($0) && plan.targets[$0]?.id != group.signature.displayID
                }) else { return }
                self.invalidate(group, reason: "显示器配置变化，正在重新连接")
            }
        }
    }

    private func waitForDisplays(_ ids: Set<UUID>, generation: UInt64) {
        guard !ids.isEmpty, captureRequested, lifecycleGeneration == generation else { return }
        let names = config.instances.filter { ids.contains($0.id) }.map(\.name).joined(separator: "、")
        displayWaitMessage = displays.isEmpty
            ? "正在等待系统提供可采集的显示器，将自动重试。"
            : "\(names) 正在等待目标显示器。可在「屏幕」重新选择。"
        for id in ids {
            updateRuntime(id: id) {
                $0.lastError = nil
                $0.needsWLEDLiveTakeover = false
                $0.status = .disconnected
            }
        }
        health.add(.displaysPending)
        retryIDs.formUnion(ids)
    }

    private func invalidate(_ group: SharedStreamGroup, reason: String) {
        cancelPerformanceCheck()
        guard captureRequested else { return }
        for id in group.memberInstanceIDs where runners[id] != nil && !group.retired.contains(id) && !state(for: id).isPausedForOverride {
            health.add(.captureFailed, id)
            updateRuntime(id: id) { $0.lastError = reason }
            runners[id]?.stop()
            retryIDs.insert(id)
        }
        scheduleRetry()
    }

    private func scheduleRetry() {
        guard !retryIDs.isEmpty, captureRequested, !isShuttingDown, recoveryTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = wakeRecovery?.retryDelay(at: now, normal: recoveryDelay) ?? recoveryDelay
        if delay < recoveryDelay { health.add(.wakeRetry, value: Int(delay)) }
        recoveryDelay = min(30, delay * 2)
        let generation = lifecycleGeneration
        for id in retryIDs {
            health.add(.retry, id, value: Int(delay))
            updateRuntime(id: id) { $0.stage = "等待重连 · \(Int(delay)) 秒后重试" }
        }
        recoveryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            guard let self, self.captureRequested, self.lifecycleGeneration == generation else { return }
            self.recoveryTask = nil
            guard self.lifecycleTask == nil, self.manualWrites.isEmpty, self.isReadyToStart else {
                self.scheduleRetry()
                return
            }
            let task = Task { @MainActor in await self.retryOutputs(generation) }
            self.lifecycleTask = task
            await task.value
            if self.lifecycleGeneration == generation { self.lifecycleTask = nil }
        }
    }

    private func retryOutputs(_ generation: UInt64) async {
        cancelPerformanceCheck()
        let wanted = retryIDs
        retryIDs.removeAll()
        for id in wanted {
            for group in streamGroups.values where group.memberInstanceIDs.contains(id) { group.retired.insert(id) }
            notifications[id] = nil
            observations[id] = nil
            if let runner = runners.removeValue(forKey: id) { await runner.stopAndWait() }
            guard lifecycleGeneration == generation else { return }
            // Keep the journal on a lost network. Recovery only restores the
            // owned sync bits, never writes power or cancels a foreign stream.
            if wledLeases[id] != nil { deferRecovery(id: id, reason: "等待恢复同步参数") }
        }
        for group in Array(streamGroups.values) where group.memberInstanceIDs.allSatisfy({ group.retired.contains($0) || runners[$0] == nil }) {
            streamGroups[group.signature] = nil
            group.probeTask?.cancel()
            await group.captureManager.stop()
        }
        guard lifecycleGeneration == generation else { return }
        activeStreamCount = streamGroups.count
        isCapturing = !runners.isEmpty
        updateStatsTimerState()
        await startCaptureInternal(generation: generation, takeover: nil, wanted: wanted)
    }

    private func repairAddress(_ id: UUID, generation: UInt64) async {
        let now = ProcessInfo.processInfo.systemUptime
        guard wakeRecovery?.deferDiscovery(at: now) != true,
              now - (lastSearch[id] ?? -100) >= 30,
              let old = config.instances.first(where: { $0.id == id && $0.isEnabled })?.wled,
              let mac = old.deviceID ?? journal?.records[id]?.original.deviceID else { return }
        lastSearch[id] = now
        if let state = try? await stateReader.readRealtimeState(config: old, compact: true), state.deviceID == mac { return }
        guard generation == lifecycleGeneration, let device = await WLEDDiscoveryService.rediscover(mac) else { return }
        var updated = old
        updated.host = device.host
        updated.httpPort = device.httpPort
        updated.deviceID = mac
        guard (try? await wledJSONClient.readRealtimeState(config: updated))?.deviceID == mac,
              generation == lifecycleGeneration,
              let i = config.instances.firstIndex(where: { $0.id == id && $0.wled == old }) else { return }
        var candidate = config
        candidate.instances[i].wled = updated
        do {
            try candidate.validate()
            if var entry = journal?.records[id] {
                guard entry.original.deviceID == mac else { return }
                entry.host = updated.host
                entry.port = updated.httpPort
                try journal?.save(entry, for: id)
            }
            config = candidate
            health.add(.rediscovered, id)
        } catch { health.add(.identityRejected, id) }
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
                deferRecovery(id: id, reason: error.wglowMessage)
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
            try await lease.release(using: wledJSONClient, reader: stateReader, power: finalPower)
            health.add(.release, id)
            // Only our acknowledged release carries an explicit power command.
            // If we yielded, another controller owns the light and its power.
            if generation == lifecycleGeneration, !lease.yielded, manualWrites[id] == nil,
               config.instances.contains(where: { $0.id == id && $0.backendKind == .wled && lease.record.matches($0.wled) }) {
                // Discard any earlier device refresh still in flight.
                manualSequence[id, default: 0] &+= 1
                updateRuntime(id: id) {
                    $0.wledInfo?.isOn = finalPower.finalPower(previous: lease.original.isOn)
                    $0.wledInfo?.isLiveActive = false
                    $0.wledInfo?.liveSource = nil
                }
            }
            finishWLEDRelease(id: id, issuedPower: finalPower, generation: generation)
        } catch let conflict as WLEDRecoveryError {
            deferRecovery(id: id, reason: conflict.localizedDescription)
        } catch {
            health.add(.releaseFailed, id)
            updateRuntime(id: id) { $0.lastError = "WLED 状态恢复失败：\(error.wglowMessage)" }
            globalError = "WLED \(lease.server.host) 状态恢复失败；再次停止或启动时将重试。"
        }
    }

    private func stopCaptureInternal(power: WLEDReleasePower, generation: UInt64, explicitStop: Bool) async {
        cancelPerformanceCheck()
        notifications.removeAll()
        observations.removeAll()
        needsCheck.removeAll()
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
        resetStatistics()
        // 先停输出，再释放设备，避免停止过程中继续覆盖原始状态。
        for runner in existingRunners { await runner.stopAndWait() }
        for group in existingGroups {
            group.probeTask?.cancel()
            await group.captureManager.stop()
        }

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
            updateRuntime(id: id) {
                $0.isPausedForOverride = false
                $0.stage = ""
                $0.socketConnected = false
                $0.status = .disconnected
            }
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
        group.captureManager.watchdog.received(
            FrameSample(base: base, width: width, height: height, rowBytes: rowBytes, hdr: hdr), at: captured)
        let processor = group.imageProcessor
        let cfg = group.captureConfig

        func distribute(_ address: UnsafeRawPointer, _ stride: Int, exposure: Double? = nil, sdrBlend: Double = 0) {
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
                                                      bytesPerRow: stride, config: cfg, pqExposure: exposure, sdrBlend: sdrBlend)
            }
            counters.capture(memberIDs, border: border, resolution: group.resolutionString(
                width: width, height: height, hdr: hdr && (cfg.dynamicRange != .automatic || processor.detectedHDR)))
            for client in group.wledRunners {
                client.submitLockedBGRABuffer(baseAddress: address, srcWidth: width, srcHeight: height,
                    bytesPerRow: stride, border: border, hdr: hdr && exposure == nil ? processor.hdrFloat : nil,
                    pqExposure: exposure, sdrBlend: sdrBlend, captured: captured)
            }
        }
        if hdr && !group.needsFullRGB && !group.shareMappedHDR && group.wledRunners.count == 1 {
            // Map only the samples read by the border scanner and LED edge rectangles.
            let mapping = processor.pqMapping(base: base, width: width, height: height, stride: rowBytes,
                                               adaptive: cfg.adaptiveHDR == true, automatic: cfg.dynamicRange == .automatic)
            distribute(base, rowBytes, exposure: mapping.exposure, sdrBlend: mapping.blend)
        } else if hdr {
            guard processor.prepareHDR(base: base, width: width, height: height, stride: rowBytes,
                    adaptive: cfg.adaptiveHDR == true, automatic: cfg.dynamicRange == .automatic, keepFloat: !group.wledRunners.isEmpty) else { return }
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
        if rt.isPausedForOverride && performanceStart?.totals[id] != nil { cancelPerformanceCheck() }
        if runtimeStates[id] != rt { runtimeStates[id] = rt }
    }

    private func updateStatsTimerState() {
        resetStatistics()
        if isCapturing {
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

    private func watchDevice(_ id: UUID) {
        guard let lease = wledLeases[id], let runner = runners[id] else { return }
        notifications[id] = WLEDNotifications(lease.server) { [weak self, weak runner] connected in
            guard let self, let runner, self.runners[id] === runner else { return }
            if self.state(for: id).socketConnected != connected {
                self.health.add(connected ? .websocket : .polling, id)
                self.updateRuntime(id: id) { $0.socketConnected = connected }
            }
            self.needsCheck.insert(id)
            self.checkWLEDOwnership()
        }
        nextWLEDCheck = 0
    }

    private func checkWLEDOwnership() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isCapturing, captureRequested, !isShuttingDown else { return }
        let periodic = now >= nextWLEDCheck
        if periodic { nextWLEDCheck = now + 3 }
        for (id, lease) in wledLeases {
            guard periodic || needsCheck.contains(id), !retryIDs.contains(id), notifications[id] != nil,
                  let client = runners[id]?.wledClient, manualWrites[id] == nil,
                  checkingWLED.insert(id).inserted else { continue }
            needsCheck.remove(id)
            let generation = lifecycleGeneration
            let revision = manualSequence[id]
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.checkingWLED.remove(id) }
                let current: WLEDRealtimeState?
                do { current = try await self.wledJSONClient.readRealtimeState(config: lease.server, compact: true) }
                catch WLEDRecoveryError.identity {
                    guard self.lifecycleGeneration == generation, self.runners[id]?.wledClient === client else { return }
                    self.health.add(.identityRejected, id)
                    client.setPaused(true)
                    if self.activeSource(for: id) == .screen {
                        self.reconnect(id, reason: WLEDRecoveryError.identity.localizedDescription)
                    } else { self.updateRuntime(id: id) { $0.lastError = WLEDRecoveryError.identity.localizedDescription } }
                    return
                } catch { current = nil }
                guard self.lifecycleGeneration == generation, self.runners[id]?.wledClient === client,
                      self.manualSequence[id] == revision, self.manualWrites[id] == nil,
                      !self.retryIDs.contains(id), var observation = self.observations[id] else { return }
                let source = self.activeSource(for: id)
                let policy = self.policy(id)
                guard let current else {
                    observation.misses += 1
                    self.observations[id] = observation
                    if observation.misses >= 2 {
                        self.health.add(.offline, id)
                        if source == .screen { self.reconnect(id, reason: "设备无响应") }
                        else { self.updateRuntime(id: id) { $0.stage = "离线 · 保留暂停状态" } }
                    }
                    return
                }
                let time = ProcessInfo.processInfo.systemUptime
                let rebooted = observation.restarted(current, now: time)
                let scene = observation.changedScene(current, targets: lease.server.targetSegments)
                let powerChanged = observation.prior.isOn != current.isOn
                observation.prior = current
                observation.observed = time
                observation.misses = 0
                observation.missingLive = current.wasLive ? 0 : observation.missingLive + 1
                self.observations[id] = observation
                let ip = client.sentFrameEvidence()?.localSourceIP ?? lease.localIP
                var conflict: String?
                do {
                    try lease.record.verifyIdentity(current, requireID: false)
                    try lease.record.verifySource(current, allowDDP: true, localIP: ip)
                    guard try WLEDOutputRoute.resolve(lease.server, current) == lease.route else {
                        throw WLEDOutputRoute.Failure.segment
                    }
                } catch { conflict = error.wglowMessage }
                if conflict == nil {
                    var info = self.state(for: id).wledInfo
                    info?.isOn = current.isOn
                    info?.isLiveActive = current.wasLive
                    info?.liveSource = current.liveMode
                    if let brightness = current.brightness { info?.brightness = brightness }
                    if let segments = current.segments {
                        info?.segments = segments
                        if let fx = segments.first(where: { $0.id == lease.server.targetSegments.first })?.effect {
                            info?.currentEffectID = fx
                        }
                    }
                    if info != self.state(for: id).wledInfo { self.updateRuntime(id: id) { $0.wledInfo = info } }
                }
                if conflict == nil && source == .screen && rebooted {
                    self.health.add(.deviceRestart, id)
                    self.reconnect(id, reason: "检测到控制器重启")
                    return
                }
                if conflict == nil && (source == .manual || source == .external) {
                    if scene || powerChanged || !current.isOn || (source == .external && current.wasLive) {
                        self.observations[id]?.holdSince = time
                    } else if policy.canResume(external: source == .external, since: observation.holdSince,
                                               now: time, state: current), self.lifecycleTask == nil {
                        self.observations[id]?.holdSince = time
                        await self.controlWLED(id: id, command: .automaticResume)
                    }
                    return
                }
                if conflict == nil {
                    conflict = lease.record.interruption(current, localIP: ip)
                    if scene { conflict = "检测到外部颜色或特效控制。" }
                }
                if let reason = conflict {
                    if source == .locator {
                        self.pausedBeforeLocator = true
                        self.stopStartLEDLocator()
                    }
                    client.setPaused(true)
                    self.wledLeases[id]?.yielded = true
                    self.wledLeases[id]?.resumeOnPower = !current.isOn
                    self.observations[id]?.holdSince = time
                    if source != .external { self.health.add(.sourceYield, id) }
                    self.updateRuntime(id: id) {
                        $0.stage = "外部控制"
                        $0.isPausedForOverride = true
                        $0.lastError = reason
                    }
                } else if source == .screen && observation.missingLive >= 3 {
                    self.reconnect(id, reason: "DDP 实时信号中断")
                }
            }
        }
    }

    private func reconnect(_ id: UUID, reason: String) {
        cancelPerformanceCheck()
        runners[id]?.stop()
        offlineIDs.insert(id)
        retryIDs.insert(id)
        updateRuntime(id: id) { $0.lastError = reason }
        scheduleRetry()
    }

    private func policy(_ id: UUID) -> SourcePolicy {
        config.instances.first(where: { $0.id == id })?.wled.policy ?? SourcePolicy()
    }

    private func canProbe(_ group: SharedStreamGroup) -> Bool {
        captureRequested && !isShuttingDown && lifecycleTask == nil &&
            streamGroups[group.signature] === group && group.memberInstanceIDs.contains {
                !group.retired.contains($0) && runners[$0] != nil && !retryIDs.contains($0)
                    && manualWrites[$0] == nil && !state(for: $0).isPausedForOverride
            } && isReadyToStart
    }

    /// Replace only the failed input. Keep the existing output sockets, paused
    /// sources and lease journal intact. The normal retry path handles a lost display.
    private func replaceCapture(_ old: SharedStreamGroup, snapshot: ScreenCaptureManager.Snapshot,
                                generation: UInt64) async {
        guard lifecycleGeneration == generation, streamGroups[old.signature] === old else { return }
        let fresh = SharedStreamGroup(signature: old.signature, captureConfig: old.captureConfig)
        fresh.memberInstanceIDs = old.memberInstanceIDs
        fresh.retired = old.retired
        fresh.wledRunners = old.wledRunners
        fresh.hyperionRunners = old.hyperionRunners
        fresh.needsFullRGB = old.needsFullRGB
        fresh.shareMappedHDR = old.shareMappedHDR
        bindCaptureCallbacks(fresh)
        streamGroups[old.signature] = fresh
        await old.captureManager.stop()
        guard generation == lifecycleGeneration else { return }
        guard isReadyToStart else {
            invalidate(fresh, reason: "正在等待显示器唤醒")
            return
        }
        do {
            try await fresh.captureManager.start(config: fresh.captureConfig, snapshot: snapshot,
                                                 resolvedID: fresh.signature.displayID)
        } catch {
            guard generation == lifecycleGeneration else { return }
            invalidate(fresh, reason: error.wglowMessage)
        }
    }

    private func checkCaptureProgress() {
        let now = DispatchTime.now().uptimeNanoseconds
        for group in streamGroups.values where group.probeTask == nil {
            let watchdog = group.captureManager.watchdog
            guard let stamp = watchdog.beginProbe(at: now), canProbe(group) else { continue }
            let generation = lifecycleGeneration
            group.probeTask = Task { @MainActor [weak self, weak group] in
                guard let group else { return }
                defer { group.probeTask = nil }
                guard self?.canProbe(group) == true else { return }
                let sample = await group.captureManager.probeFrame()
                guard let self, !Task.isCancelled, self.lifecycleGeneration == generation,
                      self.canProbe(group), watchdog.stalled(since: stamp, comparedWith: sample) else { return }
                let snapshot = try? await ScreenCaptureManager.Snapshot()
                guard !Task.isCancelled, self.lifecycleGeneration == generation,
                      self.canProbe(group), watchdog.stalled(since: stamp, comparedWith: sample) else { return }
                self.health.add(.captureStalled)
                let plan = CaptureDisplayPlan(instances: self.config.instances, displays: snapshot?.displays ?? [])
                guard let snapshot, group.memberInstanceIDs.allSatisfy({
                    group.retired.contains($0) || plan.targets[$0]?.id == group.signature.displayID
                }) else {
                    self.invalidate(group, reason: "显示器配置变化，正在重新连接")
                    return
                }
                let task = Task { @MainActor in
                    await self.replaceCapture(group, snapshot: snapshot, generation: generation)
                }
                self.lifecycleTask = task
                await task.value
                if self.lifecycleGeneration == generation { self.lifecycleTask = nil }
            }
        }
    }

    // The ownership watchdog must run even when all UI is hidden.
    private func tickStatsTimer() {
        guard isCapturing else { return }
        checkWLEDOwnership()
        checkCaptureProgress()
        guard diagnostics.isVisible, let before = previousStats else { return }
        let current = diagnosticSnapshot()
        let elapsed = current.elapsed(since: before)
        guard elapsed >= 0.25 else { return }
        previousStats = current
        var updates = [UUID: OutputMetrics]()
        for (id, sample) in current.totals {
            if let baseline = before.totals[id] {
                updates[id] = sample.metrics(since: baseline, seconds: elapsed)
            }
        }
        diagnostics.publish(updates)
        if let start = performanceStart {
            let remaining = max(1, Int(ceil(Double(DiagnosticsModel.testDuration) - current.elapsed(since: start))))
            if remaining != diagnostics.remaining { diagnostics.remaining = remaining }
        }
    }

    private func diagnosticSnapshot() -> FrameSnapshot {
        let values = counters.snapshot()
        var snapshot = FrameSnapshot(time: DispatchTime.now().uptimeNanoseconds, totals: [:])
        for (id, runner) in runners {
            var total = values[id] ?? FrameTotals()
            if let delivery = runner.wledClient?.deliveryCounters() {
                total.sent = delivery.sent
                total.dropped += delivery.coalesced + delivery.expired
            }
            snapshot.totals[id] = total
        }
        return snapshot
    }

    private func resetStatistics() {
        cancelPerformanceCheck()
        let collect = diagnostics.isVisible && isCapturing
        counters.reset(collecting: collect)
        for runner in runners.values { runner.wledClient?.setFrameCounting(collect) }
        previousStats = collect ? diagnosticSnapshot() : nil
        diagnostics.reset()
    }

    private var testableIDs: Set<UUID> {
        Set(config.instances.compactMap { item in
            guard item.isEnabled, runners[item.id] != nil, !retryIDs.contains(item.id),
                  locatingInstanceID != item.id, !state(for: item.id).isPausedForOverride else { return nil }
            return item.id
        })
    }

    public func captureDisplay(for id: UUID) -> DisplayInfo? {
        guard let group = streamGroups.values.first(where: {
            $0.memberInstanceIDs.contains(id) && !$0.retired.contains(id)
        }) else { return nil }
        return displays.first { $0.id == group.signature.displayID }
    }

    public var canTestPerformance: Bool {
        isCapturing && !testableIDs.isEmpty
    }

    public func startPerformanceCheck() {
        guard diagnostics.isVisible, canTestPerformance, performanceStart == nil else { return }
        let ids = testableIDs
        var baseline = diagnosticSnapshot()
        baseline.totals = baseline.totals.filter { ids.contains($0.key) }
        performanceStart = baseline
        diagnostics.results = [:]
        diagnostics.remaining = DiagnosticsModel.testDuration
        let deadline = baseline.time + UInt64(DiagnosticsModel.testDuration) * 1_000_000_000
        for id in ids {
            runners[id]?.wledClient?.beginLatencyTest(start: baseline.time, deadline: deadline)
        }
        performanceTask = Task { @MainActor [weak self] in
            let now = DispatchTime.now().uptimeNanoseconds
            do { if now < deadline { try await Task.sleep(nanoseconds: deadline - now) } }
            catch { return }
            guard !Task.isCancelled, let self, self.performanceStart?.time == baseline.time else { return }
            self.completePerformanceCheck()
        }
    }

    public func cancelPerformanceCheck() {
        guard let start = performanceStart else { return }
        performanceTask?.cancel()
        performanceTask = nil
        performanceStart = nil
        for id in start.totals.keys { runners[id]?.wledClient?.cancelLatencyTest() }
        diagnostics.remaining = 0
    }

    private func completePerformanceCheck() {
        guard let before = performanceStart, diagnostics.isVisible, canTestPerformance,
              Set(before.totals.keys).isSubset(of: testableIDs) else {
            cancelPerformanceCheck()
            return
        }
        let current = diagnosticSnapshot()
        var results = [UUID: PerformanceResult]()
        for (id, start) in before.totals {
            let latency = runners[id]?.wledClient?.finishLatencyTest()
            guard let end = current.totals[id] else { continue }
            results[id] = PerformanceResult(from: start, to: end,
                seconds: current.elapsed(since: before), latency: latency)
        }
        performanceStart = nil
        performanceTask = nil
        diagnostics.remaining = 0
        diagnostics.results = results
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

    private var observers = [(NotificationCenter, NSObjectProtocol)]()

    deinit {
        if let unlockToken { notify_cancel(unlockToken) }
        for (center, token) in observers { center.removeObserver(token) }
        statsTimer?.invalidate()
        performanceTask?.cancel()
        locatorTimer?.invalidate()
        recoveryTask?.cancel()
        resumeTask?.cancel()
        discoveryTask?.cancel()
    }

    private func registerSleepWakeNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        // Independent loginwindow signal for missed distributed unlock notifications.
        // Never start from this signal alone. The same console/display gate runs below.
        var token: Int32 = 0
        if notify_register_dispatch("com.apple.sessionagent.screenIsUnlocked", &token, .main, { [weak self] _ in
            Task { @MainActor in
                guard let self, self.powerGate.locked else { return }
                await self.handlePowerEvent(.lock(false))
            }
        }) == NOTIFY_STATUS_OK {
            unlockToken = token
        }
        let dnc = DistributedNotificationCenter.default()
        for (name, event) in [
            (NSNotification.Name("com.apple.screenIsLocked"), CapturePowerGate.Event.lock(true)),
            (NSNotification.Name("com.apple.screenIsUnlocked"), CapturePowerGate.Event.lock(false))
        ] {
            let token = dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.handlePowerEvent(event) }
            }
            observers.append((dnc, token))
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
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.handlePowerEvent(event) }
            }
            observers.append((nc, token))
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

    func handlePowerEvent(_ event: CapturePowerGate.Event) async {
        guard !isShuttingDown else { return }
        powerGate.observe(event, input: Self.inputCounters())
        // Cancel a pending wake immediately if any inhibitor returns.
        resumeTask?.cancel()
        resumeTask = nil
        if powerGate.shouldSuspend(policy: config.powerPolicy) {
            if captureRequested {
                health.add(.suspend)
                rememberPendingResume()
            }
            if captureRequested || isCapturing || locatingInstanceID != nil {
                await requestCapture(false, power: .turnOff)
            }
        }
        scheduleResumeIfReady()
    }

    private func scheduleResumeIfReady() {
        guard !isShuttingDown, powerGate.pendingResume, config.powerPolicy.resumeAfterWake,
              !powerGate.locked, resumeTask == nil else { return }
        let initialDelay = powerGate.firstWakeCheckDelay
        resumeTask = Task { @MainActor [weak self] in
            var delay = initialDelay
            while !Task.isCancelled {
                if delay > 0 {
                    do { try await Task.sleep(nanoseconds: delay) } catch { return }
                }
                guard let self, !Task.isCancelled, !self.isShuttingDown,
                      self.powerGate.pendingResume, self.config.powerPolicy.resumeAfterWake else { return }
                let session = Self.currentSession()
                let display = CGMainDisplayID()
                let ready = session.available && session.onConsole == true && !session.locked
                let awake = CGDisplayIsActive(display) != 0 && CGDisplayIsAsleep(display) == 0
                let stale = !self.powerGate.allInhibitorsCleared
                if self.powerGate.reconcileWake(policy: self.config.powerPolicy, sessionReady: ready,
                                                displayReady: awake, input: Self.inputCounters()) {
                    self.health.add(stale ? .wakeReconciled : .wakeConfirmed)
                    self.resumeTask = nil
                    await self.requestCapture(true, afterWake: true)
                    return
                }
                // Back off during sleep. A new notification resets the wait immediately.
                delay = self.powerGate.nextWakeCheckDelay(previous: delay, ready: ready && awake)
            }
        }
    }

    // MARK: - System Actions

    public func refreshCapturePermission() {
        let allowed = ScreenCaptureManager.hasScreenCapturePermission()
        guard hasPermission != allowed else { return }
        hasPermission = allowed
        if !allowed {
            displays = []
        } else if globalError == ScreenCaptureError.permissionDenied.localizedDescription {
            globalError = nil
        }
    }

    public func refreshDisplays() async {
        refreshCapturePermission()
        guard hasPermission else { return }
        let available = (try? await ScreenCaptureManager.listDisplays()) ?? []
        if hasPermission && displays != available { displays = available }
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
            globalError = "设置开机自启失败：\(error.wglowMessage)"
            launchAtLogin = LaunchAtLoginManager.isEnabled
        }
    }

    // MARK: - Device Control (WLED JSON API & Hyperion JSON-RPC)

    public func refreshDeviceInfo(for id: UUID) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        let generation = lifecycleGeneration
        let revision = manualSequence[id]
        switch inst.backendKind {
        case .wled:
            func stillCurrent() -> Bool {
                generation == lifecycleGeneration && revision == manualSequence[id] &&
                config.instances.contains { $0.id == id && $0.backendKind == .wled && $0.wled == inst.wled }
            }
            do {
                let info = try await wledJSONClient.fetchDeviceInfo(config: inst.wled)
                guard stillCurrent() else { return }
                updateRuntime(id: id) {
                    $0.wledInfo = info
                    if !$0.needsWLEDLiveTakeover && wledLeases[id]?.yielded != true { $0.lastError = nil }
                }
            } catch {
                guard stillCurrent() else { return }
                updateRuntime(id: id) {
                    $0.lastError = error.wglowMessage
                }
            }
        case .hyperion:
            func stillCurrent() -> Bool {
                generation == lifecycleGeneration &&
                    config.instances.contains { $0.id == id && $0.backendKind == .hyperion && $0.hyperion == inst.hyperion }
            }
            do {
                let info = try await hyperionJSONRPCClient.fetchServerInfo(config: inst.hyperion)
                guard stillCurrent() else { return }
                updateRuntime(id: id) {
                    $0.hyperionInfo = info
                    $0.lastError = nil
                }
                if id == selectedInstance?.id, let adj = info.adjustment {
                    hyperionAdjustmentDraft = adj
                }
            } catch {
                guard stillCurrent() else { return }
                updateRuntime(id: id) {
                    $0.lastError = error.wglowMessage
                }
            }
        }
    }

    private enum ManualCommand {
        case automaticResume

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
                guard lease.server.segments == server.segments, lease.server.segmentID == server.segmentID, lease.server.rgbw == server.rgbw,
                      try WLEDOutputRoute.resolve(lease.server, current) == lease.route else { throw WLEDOutputRoute.Failure.segment }
                try lease.record.verifyIdentity(current, requireID: false)
                try lease.record.verifySource(current, allowDDP: true,
                                              localIP: client?.sentFrameEvidence()?.localSourceIP ?? lease.localIP)
            } else {
                guard !current.wasLive else { throw WLEDRecoveryError.active }
                if server.segments?.isEmpty == false { _ = try WLEDOutputRoute.resolve(server, current) }
                if let id = server.segmentID, current.segments?.contains(where: { $0.id == id }) != true {
                    throw WLEDOutputRoute.Failure.segment
                }
                if server.rgbw == true && current.rgbw != true { throw WLEDOutputRoute.Failure.white }
            }
            let action: ManualCommand
            if case .automaticResume = command {
                guard current.isOn, !current.wasLive, lease?.yielded != true || (current.liveOverride ?? 0) == 0 else { return }
                action = .resume
            } else if case .power(true) = command, lease?.resumeOnPower == true {
                action = .resume
            } else {
                action = command
            }
            switch action {
            case .automaticResume, .resume:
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
                try await wledJSONClient.confirmDDPAndEnablePower(config: server, allowPowerOn: !current.isOn, sentFrame: { client.sentFrameEvidence() },
                    checkCurrent: {
                        try checkCurrent()
                        guard self.isReadyToStart, self.runners[id]?.wledClient === client else { throw CancellationError() }
                    })
                wledLeases[id]?.localIP = client.sentFrameEvidence()?.localSourceIP ?? lease.localIP
                wledLeases[id]?.resumeOnPower = false
                updateRuntime(id: id) { $0.isPausedForOverride = false }
            case .power(false), .effect, .color:
                let powerOff: Bool
                if case .power(false) = command { powerOff = true } else { powerOff = false }
                if !powerOff && client != nil &&
                    policy(id).winner(screen: true, manual: true, locator: false) != .manual {
                    updateRuntime(id: id) { $0.lastError = "屏幕优先级较高，请先停止同步或调整信号源优先级。" }
                    return
                }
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
            switch action {
            case .brightness: break
            case .resume, .automaticResume:
                health.add(.resume, id)
                wledLeases[id]?.yielded = false
                observations[id]?.holdSince = nil
                observations[id]?.missingLive = 0
                updateRuntime(id: id) { $0.stage = "同步中"; $0.lastError = nil }
            default:
                health.add(.manual, id)
                wledLeases[id]?.yielded = false
                observations[id]?.holdSince = ProcessInfo.processInfo.systemUptime
                updateRuntime(id: id) { $0.stage = client == nil ? "" : "手动控制" }
            }
            if generation == lifecycleGeneration { await refreshDeviceInfo(for: id) }
        } catch {
            if resuming { await client?.setPausedAndWait(true) }
            if pausedHere && generation == lifecycleGeneration { client?.setPaused(false) }
            updateRuntime(id: id) { $0.lastError = error.wglowMessage }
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
                updateRuntime(id: id) { $0.lastError = error.wglowMessage }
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
                updateRuntime(id: id) { $0.lastError = error.wglowMessage }
            }
        }
    }

    public func setHyperionComponent(id: UUID, component: String, enabled: Bool) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        do {
            try await hyperionJSONRPCClient.setComponentState(component: component, enabled: enabled, config: inst.hyperion)
            await refreshDeviceInfo(for: id)
        } catch {
            updateRuntime(id: id) { $0.lastError = error.wglowMessage }
        }
    }

    public func applyHyperionAdjustment(id: UUID, adjustment: HyperionAdjustment) async {
        guard let inst = config.instances.first(where: { $0.id == id }) else { return }
        do {
            try await hyperionJSONRPCClient.setAdjustment(adjustment, config: inst.hyperion)
            await refreshDeviceInfo(for: id)
        } catch {
            updateRuntime(id: id) { $0.lastError = error.wglowMessage }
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
        guard inst.wled.segments?.isEmpty != false,
              policy(id).winner(screen: runners[id] != nil, manual: state(for: id).isPausedForOverride, locator: true) == .locator else {
            updateRuntime(id: id) { $0.lastError = "请先退出多分段模式或提高定位优先级。" }
            return
        }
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
            } catch { updateRuntime(id: id) { $0.lastError = error.wglowMessage } }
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
                    updateRuntime(id: id) { $0.lastError = error.wglowMessage }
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

