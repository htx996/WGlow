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

@Suite("Precision and coordinated output")
struct PrecisionOutputCoverage {
    private let cube = """
    TITLE "Identity"
    LUT_3D_SIZE 2
    DOMAIN_MIN 0 0 0
    DOMAIN_MAX 1 1 1
    0 0 0
    1 0 0
    0 1 0
    1 1 0
    0 0 1
    1 0 1
    0 1 1
    1 1 1 # white
    """
    private let one = WLEDLayoutConfig(topCount: 1, rightCount: 0, bottomCount: 0, leftCount: 0,
                                        startOffset: 0, hardwareLEDCount: 1, blacklistCount: 0)

    @Test func cubeInterpolationAndDomain() throws {
        let lut = try CubeLUT(name: "identity",data: Data(cube.utf8))
        let v = SIMD3<Float>(0.25,0.75,0.125)
        #expect(lut.apply(v) == v)
        #expect(lut.apply(SIMD3(-2,1,2)) == SIMD3(0,1,1))
        let text = cube.replacingOccurrences(of: "DOMAIN_MAX 1 1 1", with: "DOMAIN_MAX 2 1 1")
        let extended = try CubeLUT(name: "domain",data: Data(text.utf8))
        #expect(extended.apply(.one) == SIMD3(0.5,1,1))
    }

    @Test func rejectInvalidCubes() {
        for bad in ["LUT_3D_SIZE 99", "LUT_3D_SIZE 2\n0 1 0", cube + "\n1 2 3",
                    cube.replacingOccurrences(of: "0 0 1", with: "nan 0 1"),
                    cube.replacingOccurrences(of: "DOMAIN_MAX 1", with: "DOMAIN_MAX 0")] {
            #expect(throws: CubeLUT.Failure.self) { try CubeLUT(name: "bad",data: Data(bad.utf8)) }
        }
    }

    @Test func profileMigrationAndValidation() throws {
        var config = AppConfig()
        let original = try AppConfig.importJSONData(config.exportJSONData())
        #expect(original.instances[0].calibration.highPrecision == nil)
        #expect(original.instances[0].wled.rgbw == nil)
        config.instances[0].capture.adaptiveHDR = true
        config.instances[0].calibration.cube = try CubeLUT(name: "profile",data: Data(cube.utf8))
        config.instances[0].wled.segmentID = 7
        config.instances[0].wled.delayMs = 150
        config.instances[0].wled.rgbw = true
        #expect(try AppConfig.importJSONData(config.exportJSONData()) == config)
        config.instances[0].wled.delayMs = 501
        #expect(throws: AppConfig.ConfigIOError.self) { try config.validate() }
    }

    @Test func floatingAverageAndWhiteExtraction() {
        let pixels: [UInt8] = [20,30,100,255,21,31,101,255]
        var sampler = LEDPrecisionSampler()
        var values: [Double] = []
        let color = ColorCalibrationConfig(gammaRed: 1,gammaGreen: 1,gammaBlue: 1)
        pixels.withUnsafeBytes {
            sampler.sample(base: $0.baseAddress!, width: 2,height: 1,stride: 8,hdr: nil,
                           border: .zero,layout: one,calibration: color,whiteMix: 1,into: &values)
        }
        #expect(values.count == 4)
        #expect(zip(values,[80,10,0,20.5]).allSatisfy { abs($0-$1) < 0.001 })
    }

    @Test func floatingSmoothingKeepsTheFirstFrame() {
        let engine = SmoothingEngine()
        engine.setFloatingTarget([0.499,0.501,128.2,4.0])
        var out = [UInt8]()
        let config = SmoothingConfig(enabled: true,timeMs: 100,mode: .linear)
        engine.step(now: 0,config: config,into: &out)
        #expect(out == [0,1,128,4])
        engine.setFloatingTarget([100.9,0.501,128.2,4.0])
        engine.step(now: 0.05,config: config,into: &out)
        #expect(out == [51,1,128,4])
    }

    @Test func blacklistedSeamAndLetterbox() {
        var pixels = [UInt8](repeating: 0,count: 32*24*4)
        for i in (32*4*4)..<(32*20*4) { pixels[i] = 190 }
        var sampler = LEDPrecisionSampler()
        var values: [Double] = []
        let color = ColorCalibrationConfig(gammaRed: 1,gammaGreen: 1,gammaBlue: 1)
        for corner in WLEDStartCorner.allCases {
            var layout = WLEDLayoutConfig(topCount: 5,rightCount: 3,bottomCount: 5,leftCount: 3,
                startCorner: corner,hardwareLEDCount: 18,blacklistStart: 17,blacklistCount: 1,leadingBlacklistCount: 1)
            for clockwise in [true,false] {
                layout.clockwise = clockwise
                pixels.withUnsafeBytes {
                    sampler.sample(base: $0.baseAddress!,width: 32,height: 24,stride: 128,hdr: nil,
                                   border: .init(top: 4,bottom: 4),layout: layout,calibration: color,whiteMix: nil,into: &values)
                }
                #expect(values.prefix(3).allSatisfy { $0 == 0 })
                #expect(values.suffix(3).allSatisfy { $0 == 0 })
                #expect(values[3..<51].allSatisfy { abs($0-190) < 0.01 })
            }
        }
    }

    @Test func hdrAdaptiveExposureAndFade() {
        var adaptive = HDRAdaptation()
        func gain(_ code: UInt32, _ time: Double) -> Double {
            let pixel = code<<20 | code<<10 | code
            return withUnsafePointer(to: pixel) { adaptive.measure($0,width: 1,height: 1,stride: 4,now: time) }
        }
        let dark = gain(440,0)
        let flash = gain(1023,0.04)
        #expect(dark > 1 && flash < dark && flash > 0.55)
        #expect(gain(0,0.08) == flash)
        #expect(gain(1023,0.12) < flash)
    }

    @Test func hdrDoesNotRoundTripThroughEightBits() {
        let a = HDRToneMapper.mapFloat(901*1049601,exposure: 1)
        let b = HDRToneMapper.mapFloat(902*1049601,exposure: 1)
        #expect(b.x > a.x)
        #expect((a.x*255).rounded() == (b.x*255).rounded())
    }

    @Test func splitRGBWUsesByteOffsetsAndFinalPush() {
        let bytes = (0..<1444).map { UInt8(truncatingIfNeeded: $0) }
        let packets = WLEDDDPProtocol.buildPackets(rgbBytes: bytes, sequence: 6, rgbw: true, baseOffset: 400)
        #expect(packets.count == 2)
        #expect(Array(packets[0].prefix(10)) == [0x40,6,27,1,0,0,1,144,5,160])
        #expect(Array(packets[1].prefix(10)) == [0x41,6,27,1,0,0,7,48,0,4])
        #expect(packets.flatMap { $0.dropFirst(10) } == bytes)
    }

    @Test func segmentAndCapabilityGuard() throws {
        let json = #"{"state":{"on":true,"seg":[{"id":7,"start":40,"stop":41}]},"info":{"live":false,"leds":{"rgbw":true}}}"#
        var current = try WLEDJSONClient.parseRealtimeState(data: Data(json.utf8))
        var server = WLEDServerConfig(layout: one)
        server.segmentID = 7
        server.rgbw = true
        let route = try WLEDOutputRoute.resolve(server,current)
        #expect(route.offset == 160)
        #expect(route.pattern([50,10,100]) == [40,0,90,10])
        #expect(route.pattern([0,0,0,1,1,1]).isEmpty)
        current.rgbw = false
        #expect(throws: WLEDOutputRoute.Failure.self) { try WLEDOutputRoute.resolve(server,current) }
        server.rgbw = false
        server.layout.hardwareLEDCount = 2
        #expect(throws: WLEDOutputRoute.Failure.self) { try WLEDOutputRoute.resolve(server,current) }
        server.segmentID = 3
        #expect(throws: WLEDOutputRoute.Failure.self) { try WLEDOutputRoute.resolve(server,current) }
    }

    @Test func clockNeverAccumulatesDelay() {
        let a = LEDOutputClock(synchronized: true, delayMs: 0)
        let b = LEDOutputClock(synchronized: true, delayMs: 75)
        for n in 0..<1000 {
            let frame = UInt64(n)*40_000_000
            #expect(a.deadline(frame) >= frame + 3_000_000)
            #expect(b.deadline(frame) - a.deadline(frame) == 75_000_000)
        }
        #expect(LEDOutputClock().deadline(12) == 12)
    }

    @Test func priorityForEveryCombination() {
        let order: [WLEDSource] = [.suspended,.external,.locator,.manual,.screen]
        for mask in 0..<32 {
            let v = (0..<5).map { mask & (1 << $0) != 0 }
            let winner = WLEDSource.resolve(suspended: v[0],external: v[1],locator: v[2],manual: v[3],screen: v[4])
            #expect(winner == (v.firstIndex(of: true).map { order[$0] } ?? .idle))
        }
    }
}

extension PrecisionOutputCoverage {
    @Test(arguments: [0.0, 0.32, 0.79, 1.0])
    func directPQMatchesSharedConversionAtBlackBars(blend: Double) throws {
        let w = 96, h = 54, stride = w+4
        var frame = [UInt32](repeating: 0, count: stride*h)
        for y in 8..<46 {
            for x in 0..<w {
                frame[y*stride+x] = UInt32((380+x)<<20) | UInt32((420+y)<<10) | 360
            }
        }
        var rgb = [SIMD3<Float>]()
        var bgra = [UInt8]()
        var sampler = LEDPrecisionSampler()
        let config = BlackBorderConfig()
        let layout = WLEDLayoutConfig()
        try frame.withUnsafeBytes { raw in
            let base = try #require(raw.baseAddress)
            let gain = 0.78
            let ok = HDRToneMapper.convert(baseAddress: base,width: w,height: h,bytesPerRow: stride*4,
                exposure: gain,keepFloat: true,sdrBlend: blend,into: &bgra,rgb: &rgb)
            #expect(ok)
            let direct = ImageProcessor.detectBlackBorderBGRA(baseAddress: base,width: w,height: h,bytesPerRow: stride*4,
                                                              config: config,pqExposure: gain,sdrBlend: blend)
            try bgra.withUnsafeBytes { mapped in
                let address = try #require(mapped.baseAddress)
                let shared = ImageProcessor.detectBlackBorderBGRA(baseAddress: address,width: w,height: h,bytesPerRow: w*4,config: config)
                #expect(direct == shared)
                #expect(direct.top > 0)
                for mode in ColorSamplingMode.allCases {
                    let calibration = ColorCalibrationConfig(samplingMode: mode)
                    var a = [Double](), b = [Double]()
                    sampler.sample(base: base,width: w,height: h,stride: stride*4,hdr: nil,pqExposure: gain,sdrBlend: blend,
                                   border: direct,layout: layout,calibration: calibration,whiteMix: nil,into: &a)
                    sampler.sample(base: address,width: w,height: h,stride: w*4,hdr: rgb,
                                   border: shared,layout: layout,calibration: calibration,whiteMix: nil,into: &b)
                    #expect(a.count == 360)
                    #expect(a == b)
                }
            }
        }
    }
}
