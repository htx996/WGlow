import Foundation
import Testing
@testable import HyperionCore

@Suite("Pipeline regression tests")
struct PipelineRegressionTests {
    @Test("First letterboxed frame lights the physical seam without a delayed brightness jump")
    func initialLetterboxAtPhysicalSeam() {
        let width = 320, height = 180
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        for y in 24..<(height - 24) {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                bgra[offset] = 180
                bgra[offset + 1] = 180
                bgra[offset + 2] = 180
                bgra[offset + 3] = 255
            }
        }
        let layout = WLEDLayoutConfig(topCount: 35, rightCount: 18, bottomCount: 28, leftCount: 19,
            startCorner: .bottomLeft, clockwise: true, startOffset: 81, hardwareLEDCount: 120,
            blacklistStart: 100, blacklistCount: 20)
        let capture = CaptureConfig(blackBorder: BlackBorderConfig(enabled: true, threshold: 13,
            consistentFrameCount: 50))
        let lut = ColorLUT(calibration: ColorCalibrationConfig(gammaRed: 1, gammaGreen: 1, gammaBlue: 1))
        let processor = ImageProcessor()
        var output: [UInt8] = []
        bgra.withUnsafeBytes { bytes in
            let border = processor.detectActiveBorder(baseAddress: bytes.baseAddress!, width: width,
                height: height, bytesPerRow: width * 4, config: capture)
            #expect(border.top > 0 && border.bottom > 0)
            WLEDDDPProtocol.sampleEdgeLEDsBGRA(baseAddress: bytes.baseAddress!, srcWidth: width,
                srcHeight: height, bytesPerRow: width * 4, border: border, layout: layout,
                lut: lut, into: &output)
        }
        #expect(Array(output[0..<3]) == [180, 180, 180])
        #expect(Array(output[99 * 3..<(99 * 3 + 3)]) == [180, 180, 180])
        #expect(output[100 * 3..<120 * 3].allSatisfy { $0 == 0 })

        // On unlock a transient full-screen frame can arrive before the video.
        // It must not lock in the zero border for the next two seconds.
        processor.resetBorderState()
        let fullFrame = [UInt8](repeating: 180, count: width * height * 4)
        fullFrame.withUnsafeBytes { bytes in
            for _ in 0..<4 {
                let border = processor.detectActiveBorder(baseAddress: bytes.baseAddress!, width: width,
                    height: height, bytesPerRow: width * 4, config: capture)
                #expect(border.isZero)
            }
        }
        bgra.withUnsafeBytes { bytes in
            let border = processor.detectActiveBorder(baseAddress: bytes.baseAddress!, width: width,
                height: height, bytesPerRow: width * 4, config: capture)
            #expect(border.top > 0 && border.bottom > 0)
            WLEDDDPProtocol.sampleEdgeLEDsBGRA(baseAddress: bytes.baseAddress!, srcWidth: width,
                srcHeight: height, bytesPerRow: width * 4, border: border, layout: layout,
                lut: lut, into: &output)
        }
        #expect(Array(output[0..<3]) == [180, 180, 180])
        #expect(Array(output[99 * 3..<(99 * 3 + 3)]) == [180, 180, 180])
    }

    @Test("SDR sampling modes produce expected black/white averages")
    func samplingModes() {
        let cases: [(ColorSamplingMode, UInt8)] = [(.mean, 128), (.linearLight, 188), (.meanSquared, 180)]
        let layout = WLEDLayoutConfig(topCount: 1, rightCount: 0, bottomCount: 0, leftCount: 0,
            startCorner: .topLeft, startOffset: 0, hardwareLEDCount: 0, blacklistStart: 0, blacklistCount: 0)
        for (mode, expected) in cases {
            let lut = ColorLUT(calibration: ColorCalibrationConfig(gammaRed: 1, gammaGreen: 1, gammaBlue: 1, samplingMode: mode))
            let rgb = Data([0, 0, 0, 255, 255, 255])
            let sampled = WLEDDDPProtocol.sampleEdgeLEDs(rgbData: rgb, width: 2, height: 1, layout: layout, lut: lut)
            #expect(sampled == [expected, expected, expected])
            let bgra: [UInt8] = [0, 0, 0, 255, 255, 255, 255, 255]
            var output: [UInt8] = []
            bgra.withUnsafeBytes { bytes in
                WLEDDDPProtocol.sampleEdgeLEDsBGRA(baseAddress: bytes.baseAddress!, srcWidth: 2, srcHeight: 1,
                    bytesPerRow: 8, border: .zero, layout: layout, lut: lut, into: &output)
            }
            #expect(output == sampled)
        }
    }

    @Test("Linear smoothing reaches target at configured duration")
    func linearSmoothing() throws {
        let engine = SmoothingEngine()
        let cfg = SmoothingConfig(enabled: true, timeMs: 100, mode: .linear)
        engine.setTarget([0, 0, 0])
        #expect(engine.step(now: 1, config: cfg) == [0, 0, 0])
        engine.setTarget([200, 100, 0])
        let middle = try #require(engine.step(now: 1.05, config: cfg))
        #expect(middle == [100, 50, 0])
        #expect(engine.step(now: 1.10, config: cfg) == [200, 100, 0])
    }

    @Test("Changing the black threshold invalidates converged smoothing output")
    func thresholdChange() {
        let engine = SmoothingEngine()
        var cfg = SmoothingConfig(enabled: true)
        engine.setTarget([5, 20, 5])
        #expect(engine.step(now: 1, config: cfg) == [5, 20, 5])
        cfg.minOutputValue = 10
        #expect(engine.step(now: 1.1, config: cfg) == [0, 20, 0])
    }

    @Test("Import rejects excessive layout counts and invalid Hyperion priorities")
    func invalidImport() throws {
        var inst = LEDInstanceConfig()
        inst.wled.layout.topCount = Int.max
        let data = try AppConfig(instances: [inst]).exportJSONData()
        #expect(throws: AppConfig.ConfigIOError.self) { _ = try AppConfig.importJSONData(data) }
        inst = LEDInstanceConfig(backendKind: .hyperion)
        inst.hyperion.priority = 99
        #expect(throws: AppConfig.ConfigIOError.self) { try AppConfig(instances: [inst]).validate() }
        inst.hyperion.priority = 100
        try AppConfig(instances: [inst]).validate()
        inst.hyperion.priority = 199
        try AppConfig(instances: [inst]).validate()
        inst.hyperion.priority = 200
        #expect(throws: AppConfig.ConfigIOError.self) { try AppConfig(instances: [inst]).validate() }
    }

    @Test("Duplicate active endpoints are rejected")
    func duplicateEndpoints() throws {
        let a = LEDInstanceConfig()
        var b = LEDInstanceConfig()
        #expect(throws: AppConfig.ConfigIOError.self) { try AppConfig(instances: [a, b]).validate() }
        b.isEnabled = false
        try AppConfig(instances: [a, b]).validate()
    }

    @Test("WLED release restores owned fields without modifying segments")
    func restoreWLED() throws {
        let data = Data(#"{"state":{"on":false,"lor":1,"udpn":{"send":true,"recv":false}},"info":{"live":false}}"#.utf8)
        let before = try WLEDJSONClient.parseRealtimeState(data: data)
        let payload = WLEDJSONClient.releaseLiveStreamPayload(original: before)
        #expect(payload["live"] as? Bool == false)
        #expect(payload["on"] as? Bool == false)
        #expect(payload["lor"] as? Int == 1)
        #expect((payload["udpn"] as? [String: Bool]) == ["send": true, "recv": false])
        #expect(payload["seg"] == nil)
        #expect(throws: WLEDJSONError.self) {
            _ = try WLEDJSONClient.parseRealtimeState(data: Data("{}".utf8))
        }
    }

    @Test("DDP preparation never creates an infinite JSON live lock")
    func finiteDDPTimeout() {
        let preparation = WLEDJSONClient.resumeLiveStreamPayload()
        #expect(preparation["live"] == nil)
        #expect(preparation["on"] == nil)
        #expect(preparation["lor"] as? Int == 0)
        #expect(WLEDJSONClient.resumeLiveStreamPayload(disableUDPSync: false)["udpn"] == nil)
        let clear = WLEDJSONClient.clearRealtimeModePayload()
        #expect(clear.count == 1)
        #expect(clear["live"] as? Bool == false)
    }

    @Test("Ordinary startup refuses existing live mode without modifying WLED")
    @MainActor
    func ordinaryStartupDoesNotClearLive() async throws {
        let live = WLEDRealtimeState(isOn: true, liveOverride: 0, udpSync: nil, wasLive: true)
        var operations: [String] = []
        do {
            _ = try await WLEDJSONClient.prepareRealtimeSnapshot(
                allowTakeover: false,
                read: { operations.append("read"); return live },
                clear: { operations.append("clear") },
                wait: { operations.append("wait") },
                checkCurrent: {}
            )
            Issue.record("Expected alreadyLive")
        } catch WLEDJSONError.alreadyLive {}
        #expect(operations == ["read"])
    }

    @Test("Explicit takeover clears stale realtime mode and snapshots the resulting state")
    @MainActor
    func recoverStaleLock() async throws {
        let live = WLEDRealtimeState(isOn: true, liveOverride: 2, udpSync: nil, wasLive: true)
        let inactive = WLEDRealtimeState(isOn: false, liveOverride: 0,
            udpSync: WLEDUDPSyncState(send: true, recv: false), wasLive: false)
        var operations: [String] = []
        var reads = 0
        let restored = try await WLEDJSONClient.prepareRealtimeSnapshot(
            allowTakeover: true,
            read: { operations.append("read"); reads += 1; return reads == 1 ? live : inactive },
            clear: { operations.append("clear") },
            wait: { operations.append("wait") },
            checkCurrent: {}
        )
        #expect(operations == ["read", "clear", "wait", "read"])
        #expect(restored == inactive)
        let restore = WLEDJSONClient.releaseLiveStreamPayload(original: restored)
        #expect(restore["on"] as? Bool == false)
        #expect((restore["udpn"] as? [String: Bool]) == ["send": true, "recv": false])
    }

    @Test("Takeover declines when a realtime sender immediately returns")
    @MainActor
    func refuseRecurringLive() async throws {
        let live = WLEDRealtimeState(isOn: true, liveOverride: 0, udpSync: nil, wasLive: true)
        var clears = 0
        do {
            _ = try await WLEDJSONClient.prepareRealtimeSnapshot(
                allowTakeover: true,
                read: { live },
                clear: { clears += 1 },
                wait: {},
                checkCurrent: {}
            )
            Issue.record("Expected realtimeStillActive")
        } catch WLEDJSONError.realtimeStillActive {}
        #expect(clears == 1)
    }

    @Test("Inactive WLED needs no takeover and cancelled requests cannot clear live mode")
    @MainActor
    func noUnnecessaryOrCancelledTakeover() async throws {
        let inactive = WLEDRealtimeState(isOn: true, liveOverride: 0, udpSync: nil, wasLive: false)
        let active = WLEDRealtimeState(isOn: true, liveOverride: 0, udpSync: nil, wasLive: true)
        var clears = 0
        let original = try await WLEDJSONClient.prepareRealtimeSnapshot(
            allowTakeover: true, read: { inactive }, clear: { clears += 1 },
            wait: {}, checkCurrent: {})
        #expect(original == inactive)
        do {
            _ = try await WLEDJSONClient.prepareRealtimeSnapshot(
                allowTakeover: true, read: { active }, clear: { clears += 1 },
                wait: {}, checkCurrent: { throw CancellationError() })
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(clears == 0)
    }

    @Test("Optional new sampling and smoothing fields survive JSON round trip")
    func optionsRoundTrip() throws {
        var inst = LEDInstanceConfig()
        inst.calibration.samplingMode = .linearLight
        inst.smoothing.mode = .linear
        let config = AppConfig(instances: [inst])
        #expect(try AppConfig.importJSONData(config.exportJSONData()) == config)
    }
}
