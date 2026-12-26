import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import CoreGraphics

public struct DisplayInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: UInt32
    public let width: Int
    public let height: Int
    public let isMain: Bool

    public var displayName: String {
        let tag = isMain ? "（主屏）" : ""
        return "显示器 #\(id) \(width)×\(height)\(tag)"
    }
}

public enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case displayNotFound
    case streamStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "缺少“屏幕录制”权限，请在系统设置 -> 隐私与安全性 -> 屏幕与系统音频录制中允许本应用。"
        case .displayNotFound:
            return "未找到目标显示器。"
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

    public static func listDisplays() async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        return content.displays.map { d in
            DisplayInfo(id: d.displayID, width: d.width, height: d.height, isMain: d.displayID == mainID)
        }.sorted { a, b in
            if a.isMain != b.isMain { return a.isMain }
            return a.id < b.id
        }
    }

    public func start(config: CaptureConfig) async throws {
        await stop()

        guard Self.hasScreenCapturePermission() else {
            Self.requestScreenCapturePermission()
            throw ScreenCaptureError.permissionDenied
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenCaptureError.streamStartFailed(error.localizedDescription)
        }

        let mainID = CGMainDisplayID()
        let selectedDisplay: SCDisplay?
        if let targetID = config.displayID {
            selectedDisplay = content.displays.first { $0.displayID == targetID }
        } else {
            selectedDisplay = content.displays.first { $0.displayID == mainID }
                ?? content.displays.first
        }

        guard let display = selectedDisplay else {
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

        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.showsCursor = config.showsCursor
        streamConfig.queueDepth = 3
        let fps = max(1, min(120, config.maxFPS))
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))

        let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await newStream.startCapture()
        } catch {
            throw ScreenCaptureError.streamStartFailed(error.localizedDescription)
        }

        self.stream = newStream
    }

    public func stop() async {
        guard let existing = stream else { return }
        stream = nil
        do {
            try await existing.stopCapture()
        } catch {
            // 忽略停止阶段的已断开错误
        }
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
                        return
                    }
                }
            }
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(pixelBuffer) > 0, CVPixelBufferGetHeight(pixelBuffer) > 0 else { return }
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

