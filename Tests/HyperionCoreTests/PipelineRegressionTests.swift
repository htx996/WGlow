import Foundation
import Testing
@testable import HyperionCore

@Suite("Pipeline regression tests")
struct PipelineRegressionTests {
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

    @Test("Optional new sampling and smoothing fields survive JSON round trip")
    func optionsRoundTrip() throws {
        var inst = LEDInstanceConfig()
        inst.calibration.samplingMode = .linearLight
        inst.smoothing.mode = .linear
        let config = AppConfig(instances: [inst])
        #expect(try AppConfig.importJSONData(config.exportJSONData()) == config)
    }
}
