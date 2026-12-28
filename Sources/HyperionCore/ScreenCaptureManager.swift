import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import CoreGraphics
import ColorSync

public struct DisplayInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: UInt32
    public let width: Int
    public let height: Int
    public let isMain: Bool
    public let uuid: UUID?

    init(id: UInt32, width: Int, height: Int, isMain: Bool, uuid: UUID? = nil) {
        self.id = id
        self.width = width
        self.height = height
        self.isMain = isMain
        self.uuid = uuid
    }

    fileprivate init(_ display: SCDisplay, main: UInt32) {
        let uuid = CGDisplayCreateUUIDFromDisplayID(display.displayID)?.takeRetainedValue()
        self.init(id: display.displayID, width: display.width, height: display.height, isMain: display.displayID == main,
                  uuid: uuid.flatMap { UUID(uuidString: CFUUIDCreateString(nil, $0) as String) })
    }

    public var displayName: String {
        let tag = isMain ? "（主屏）" : ""
        return "显示器 #\(id) \(width)×\(height)\(tag)"
    }
}

extension CaptureConfig {
    public mutating func selectDisplay(_ display: DisplayInfo?) {
        displayID = display?.id
        displayUUID = display?.uuid
    }

    /// Never fall back from an explicitly selected UUID to a recycled numeric ID.
    public func resolvedDisplay(in available: [DisplayInfo], allowLegacyFallback: Bool = true) -> DisplayInfo? {
        if let displayUUID {
            let matches = available.filter { $0.uuid == displayUUID }
            return matches.count == 1 ? matches.first : nil
        }
        guard let displayID else { return available.first(where: \.isMain) }
        if let exact = available.first(where: { $0.id == displayID }) { return exact }
        guard allowLegacyFallback, available.count == 1, available[0].isMain else { return nil }
        return available[0]
    }
}

/// Resolve all outputs against the same ScreenCaptureKit enumeration. A missing
/// screen must not redirect two distinct saved targets to the same physical display.
extension AppConfig {
    public func effectiveDisplay(for id: UUID, in displays: [DisplayInfo]) -> DisplayInfo? {
        CaptureDisplayPlan(instances: instances, displays: displays).targets[id]
    }
}

struct CaptureDisplayPlan {
    let targets: [UUID: DisplayInfo]
    let missing: Set<UUID>

    init(instances: [LEDInstanceConfig], displays: [DisplayInfo]) {
        let enabled = instances.filter(\.isEnabled)
        let legacyOnly = enabled.allSatisfy { $0.capture.displayUUID == nil && $0.capture.displayID != nil }
        let singleTarget = legacyOnly && Set(enabled.compactMap { $0.capture.displayID }).count == 1
        var targets = [UUID: DisplayInfo]()
        var missing = Set<UUID>()
        for inst in enabled {
            if let screen = inst.capture.resolvedDisplay(in: displays, allowLegacyFallback: singleTarget) {
                targets[inst.id] = screen
            } else {
                missing.insert(inst.id)
            }
        }
        self.targets = targets
        self.missing = missing
    }
}

public enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case displayNotFound
    case unsupportedHDR
    case unexpectedFrameFormat
    case streamStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "缺少“屏幕录制”权限，请在系统设置 -> 隐私与安全性 -> 屏幕与系统音频录制中允许本应用。"
        case .displayNotFound:
            return "未找到目标显示器。"
        case .unsupportedHDR:
            return "HDR 采集需要 Apple Silicon 与 macOS 15 或更高版本。请使用 SDR 模式。"
        case .unexpectedFrameFormat:
            return "实际屏幕帧格式或 HDR 色彩标记与设置不一致，请切回 SDR 或检查系统。"
        case .streamStartFailed(let msg):
            return "无法启动 ScreenCaptureKit 采集：\(msg)"
        }
    }
}

/// 基于 ScreenCaptureKit 持久化 `SCStream` 的 macOS 原生屏幕采集器。
/// 特性：
/// - 启动或切换显示器时只枚举一次 `SCShareableContent`
/// - 通过 `SCStreamConfiguration.sourceRect` 在 GPU 端直接完成手动裁剪与降采样
public final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let captureQueue: DispatchQueue
    private var stream: SCStream?
    let watchdog = CaptureWatchdog()
    private let probeLock = NSLock()
    private var probeSource: (SCContentFilter, SCStreamConfiguration)?
    private var expectedPixelFormat: OSType = kCVPixelFormatType_32BGRA
    private var formatErrorReported = false

    public static var supportsHDRCapture: Bool {
        #if arch(arm64)
        if #available(macOS 15.0, *) { return true }
        #endif
        return false
    }

    public var onFrame: ((CVPixelBuffer) -> Void)?
    public var onError: ((Error) -> Void)?
    public var onDisplaysChanged: (() -> Void)?

    private var hasRegisteredReconfig = false

    public init(label: String = "com.hyperionswift.capture") {
        self.captureQueue = DispatchQueue(label: label, qos: .userInitiated)
        super.init()
        registerDisplayReconfigurationCallback()
    }

    deinit {
        if hasRegisteredReconfig {
            CGDisplayRemoveReconfigurationCallback(Self.displayReconfigCallback, Unmanaged.passUnretained(self).toOpaque())
        }
    }

    public static func hasScreenCapturePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    struct Snapshot {
        let displays: [DisplayInfo]
        private let screens: [SCDisplay]

        init() async throws {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            screens = content.displays.filter { $0.displayID != 0 && $0.width > 0 && $0.height > 0 }
            displays = screens.map { DisplayInfo($0, main: mainID) }.sorted { a, b in
                if a.isMain != b.isMain { return a.isMain }
                return a.id < b.id
            }
        }

        func screen(for id: UInt32) -> SCDisplay? { screens.first { $0.displayID == id } }
    }

    public static func listDisplays() async throws -> [DisplayInfo] {
        try await Snapshot().displays
    }

    public func start(config: CaptureConfig) async throws {
        await stop()
        guard Self.hasScreenCapturePermission() else {
            Self.requestScreenCapturePermission()
            throw ScreenCaptureError.permissionDenied
        }
        let snapshot: Snapshot
        do { snapshot = try await Snapshot() }
        catch { throw ScreenCaptureError.streamStartFailed(error.wglowMessage) }
        guard let target = config.resolvedDisplay(in: snapshot.displays) else { throw ScreenCaptureError.displayNotFound }
        try await start(config: config, snapshot: snapshot, resolvedID: target.id)
    }

    func start(config: CaptureConfig, snapshot: Snapshot, resolvedID: UInt32) async throws {
        if stream != nil { await stop() }
        guard Self.hasScreenCapturePermission() else { throw ScreenCaptureError.permissionDenied }
        guard let display = snapshot.screen(for: resolvedID), CGDisplayIsOnline(resolvedID) != 0 else {
            throw ScreenCaptureError.displayNotFound
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let streamConfig = SCStreamConfiguration()
        // GPU 端直接降采样到目标分辨率
        streamConfig.width = max(16, min(640, config.targetWidth))
        streamConfig.height = max(9, min(360, config.targetHeight))

        // 手动裁剪直接使用 sourceRect，由 macOS GPU 硬件裁剪，避免放大采集分辨率
        if !config.crop.isZero {
            let x = max(0, min(display.width - 16, config.crop.left))
            let y = max(0, min(display.height - 9, config.crop.top))
            let w = max(16, display.width - x - max(0, config.crop.right))
            let h = max(9, display.height - y - max(0, config.crop.bottom))
            streamConfig.sourceRect = CGRect(x: x, y: y, width: w, height: h)
        }

        if config.dynamicRange == .hdrPQ || (config.dynamicRange == .automatic && Self.supportsHDRCapture) {
            guard Self.supportsHDRCapture else { throw ScreenCaptureError.unsupportedHDR }
            if #available(macOS 15.0, *) {
                guard CGColorSpace(name: CGColorSpace.displayP3_PQ) != nil else { throw ScreenCaptureError.unsupportedHDR }
                streamConfig.captureDynamicRange = .hdrCanonicalDisplay
                streamConfig.pixelFormat = kCVPixelFormatType_ARGB2101010LEPacked
                streamConfig.colorSpaceName = CGColorSpace.displayP3_PQ
            }
        } else {
            streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
            streamConfig.colorSpaceName = CGColorSpace.sRGB
        }
        expectedPixelFormat = streamConfig.pixelFormat
        formatErrorReported = false
        streamConfig.showsCursor = config.showsCursor
        streamConfig.queueDepth = 3
        let fps = max(1, min(120, config.maxFPS))
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))

        let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await newStream.startCapture()
        } catch {
            try? newStream.removeStreamOutput(self, type: .screen)
            if config.dynamicRange == .automatic && expectedPixelFormat != kCVPixelFormatType_32BGRA {
                var fallback = config
                fallback.dynamicRange = .sdr
                try await start(config: fallback, snapshot: snapshot, resolvedID: resolvedID)
                return
            }
            throw ScreenCaptureError.streamStartFailed(error.wglowMessage)
        }

        self.stream = newStream
        probeLock.withLock { probeSource = (filter, streamConfig) }
    }

    public func stop() async {
        guard let existing = stream else { return }
        stream = nil
        probeLock.withLock { probeSource = nil }
        try? existing.removeStreamOutput(self, type: .screen)
        do {
            try await existing.stopCapture()
        } catch {
            // 忽略停止阶段的已断开错误
        }
    }

    /// Run only after prolonged silence, using the live stream's display, crop,
    /// pixel format and scale. A failed check is not evidence of a stall.
    func probeFrame() async -> FrameSample? {
        guard let (filter, config) = probeLock.withLock({ probeSource }), !Task.isCancelled,
              let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
              !Task.isCancelled, let buffer = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetPixelFormatType(buffer) == config.pixelFormat,
              CVPixelBufferGetWidth(buffer) == config.width, CVPixelBufferGetHeight(buffer) == config.height,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        return FrameSample(base: base, width: config.width, height: config.height,
                           rowBytes: CVPixelBufferGetBytesPerRow(buffer),
                           hdr: config.pixelFormat == kCVPixelFormatType_ARGB2101010LEPacked)
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
           CFArrayGetCount(attachments) > 0,
           let rawDict = CFArrayGetValueAtIndex(attachments, 0) {
            let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
            let statusKey = SCStreamFrameInfo.status.rawValue as CFString
            if let rawVal = CFDictionaryGetValue(dict, Unmanaged.passUnretained(statusKey).toOpaque()) {
                let cfVal = Unmanaged<CFTypeRef>.fromOpaque(rawVal).takeUnretainedValue()
                if CFGetTypeID(cfVal) == CFNumberGetTypeID() {
                    var statusRaw: Int = 0
                    if CFNumberGetValue(unsafeBitCast(cfVal, to: CFNumber.self), .nsIntegerType, &statusRaw),
                       let status = SCFrameStatus(rawValue: statusRaw),
                       status != .complete && status != .started {
                        if status == .idle { watchdog.received(nil, at: DispatchTime.now().uptimeNanoseconds) }
                        return
                    }
                }
            }
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetWidth(pixelBuffer) > 0, CVPixelBufferGetHeight(pixelBuffer) > 0 else { return }
        var matches = CVPixelBufferGetPixelFormatType(pixelBuffer) == expectedPixelFormat
        if expectedPixelFormat == kCVPixelFormatType_ARGB2101010LEPacked {
            // Reject explicit conflicting metadata. Missing attachments use the explicitly requested space.
            if let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String {
                matches = matches && transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
            }
            if let primaries = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String {
                matches = matches && primaries == (kCVImageBufferColorPrimaries_P3_D65 as String)
            }
        }
        guard matches else {
            if !formatErrorReported {
                formatErrorReported = true
                onError?(ScreenCaptureError.unexpectedFrameFormat)
            }
            return
        }
        onFrame?(pixelBuffer)
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }

    // MARK: - Display hot-plug

    private func registerDisplayReconfigurationCallback() {
        let result = CGDisplayRegisterReconfigurationCallback(
            Self.displayReconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        hasRegisteredReconfig = (result == .success)
    }

    private static let displayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo else { return }
        if flags.contains(.addFlag) || flags.contains(.removeFlag) || flags.contains(.setMainFlag) {
            let manager = Unmanaged<ScreenCaptureManager>.fromOpaque(userInfo).takeUnretainedValue()
            manager.onDisplaysChanged?()
        }
    }
}

