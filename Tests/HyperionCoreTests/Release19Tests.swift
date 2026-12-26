import Testing
import Foundation
@testable import HyperionCore

@Suite("WGlow 0.1.5–0.1.9")
struct Release19Tests {
    private func device(on: Bool = true, live: Bool = false, lor: Int = 0) -> WLEDRealtimeState {
        WLEDRealtimeState(isOn: on, liveOverride: lor, udpSync: nil, wasLive: live, deviceID: "02:00:12:34:56:78")
    }

    @Test func priorityAndTimeout() {
        var p = SourcePolicy()
        #expect(p.winner(screen: true, manual: true, locator: true) == .locator)
        p.screen = 255
        #expect(p.winner(screen: true, manual: true, locator: true) == .screen)
        p.manual = 255
        #expect(p.winner(screen: true, manual: true, locator: false) == .manual)
        #expect(!p.canResume(external: true, since: 1, now: 3601, state: device()))
        p.externalSeconds = 5
        #expect(!p.canResume(external: true, since: 1, now: 5, state: device()))
        #expect(p.canResume(external: true, since: 1, now: 6, state: device()))
        for state in [device(on: false), device(live: true), device(lor: 2)] {
            #expect(!p.canResume(external: true, since: 1, now: 7, state: state))
        }
    }

    @Test func deviceRestartAndExternalControl() throws {
        let packet = #"{"info":{"uptime":2400,"live":true,"mac":"020012345678"},"state":{"on":true,"lor":0,"bri":44,"ps":-1,"seg":[{"id":0,"start":0,"stop":4,"col":[[1,2,3]],"fx":5}]}}"#
        let original = try WLEDJSONClient.parseRealtimeState(data: Data(packet.utf8))
        let watch = DeviceObservation(prior: original, observed: 100)
        var current = original
        current.brightness = 153
        #expect(!watch.changedScene(current, targets: [0]))
        current.segments?[0].color = [120,170,33]
        #expect(watch.changedScene(current, targets: [0]))
        #expect(!watch.changedScene(current, targets: [2]))
        #expect(!watch.restarted(original, now: 106))
        current.uptime = 4
        #expect(watch.restarted(current, now: 108))
        current.uptime = 2408
        #expect(!watch.restarted(current, now: 108))
    }

    @Test func changedEndpointClearsPin() {
        var server = WLEDServerConfig()
        server.deviceID = device().deviceID
        server.host = "new.local"
        #expect(server.deviceID == nil)
    }

    @Test func logIsBoundedAndAnonymous() {
        var log = HealthLog()
        let id = UUID()
        for _ in 0..<1024 { log.add(.offline, id) }
        #expect(!log.report.contains(id.uuidString))
        #expect(log.report.split(separator: "\n").count <= 514)
        #expect(log.report.contains("#1 offline"))
    }

    @Test func sparsePacketPushAndOffsets() throws {
        var server = WLEDServerConfig()
        server.segments = [.init(id: 2), .init(id: 1)]
        var state = device()
        state.segments = [.init(id: 1, start: 10, stop: 12, white: true, effect: 0),
                          .init(id: 2, start: 512, stop: 913, white: true, effect: 0)]
        state.rgbw = true
        server.rgbw = true
        let route = try WLEDOutputRoute.resolve(server, state)
        let bytes = (0..<(403*4)).map { UInt8(truncatingIfNeeded: $0) }
        let packets = route.packets(bytes, sequence: 3)
        #expect(packets.map { $0[0] } == [64,64,65])
        #expect(packets.map { $0[1] } == [3,3,3])
        #expect(packets.map { $0[2] } == [27,27,27])
        #expect(packets.map { Int($0[6])*256 + Int($0[7]) } == [40,2048,3488])
        #expect(packets.flatMap { $0.dropFirst(10) } == bytes)
        #expect(route.packets([1], sequence: 1).isEmpty)
        state.segments?.append(.init(id: 3,start: 9, stop: 13, white: true, effect: 0))
        server.segments?.append(.init(id: 3))
        #expect(throws: WLEDOutputRoute.Failure.self) { try WLEDOutputRoute.resolve(server,state) }
    }

    @Test func independentRegionsAndWhiteGain() {
        var sampler = SegmentSampler()
        var roof = SegmentProfile(id: 1)
        roof.reverse = true
        var floor = SegmentProfile(id: 2)
        floor.region = .bottom
        floor.brightness = 0.5
        var ambient = SegmentProfile(id: 3)
        ambient.region = .ambient
        var solid = SegmentProfile(id: 4)
        solid.region = .solid
        let route = WLEDOutputRoute(whiteMix: 1, whiteGain: 0.5, spans: [
            .init(profile: roof,start: 0,count: 2), .init(profile: floor,start: 5,count: 1),
            .init(profile: ambient,start: 7,count: 1), .init(profile: solid,start: 9,count: 1)])
        var pixels = [UInt32](repeating: 0xff0000ff, count: 100)
        for i in 0..<5 { pixels[i] = 0xffff0000 }
        for i in 5..<10 { pixels[i] = 0xff00ff00 }
        var output = [Double]()
        let color = ColorCalibrationConfig(gammaRed: 1, gammaGreen: 1, gammaBlue: 1, blackThreshold: 0)
        pixels.withUnsafeBytes {
            sampler.sample(route, base: $0.baseAddress!,width: 10,height: 10,stride: 40,hdr: nil,exposure: nil,
                           border: .zero,layout: .init(),calibration: color,into: &output)
        }
        #expect(Array(output.prefix(8)) == [0,255,0,0,255,0,0,0])
        #expect(output[10] == 127.5)
        #expect(output[14] > 200 && output[14] < 225)
        #expect(output[19] == 127.5)
    }

    @Test func acceptsFull65Cube() throws {
        let data = Data(("LUT_3D_SIZE 65\n" + String(repeating: "0.125 0.25 0.75\n",count: 65*65*65)).utf8)
        let lut = try CubeLUT(name: "large", data: data)
        #expect(lut.size == 65)
        #expect(lut.apply(.one) == SIMD3<Float>(0.125,0.25,0.75))
        #expect(throws: CubeLUT.Failure.self) { try CubeLUT(name: "", data: Data("LUT_3D_SIZE 66".utf8)) }
    }

    @Test func autoHDRHysteresis() {
        var adaptive = HDRAdaptation()
        func feed(_ code: UInt32, _ time: Double) {
            let pixel = code*1049601
            _ = withUnsafePointer(to: pixel) { adaptive.measure($0,width: 1,height: 1,stride: 4,now: time) }
        }
        feed(480,0)
        feed(820,0.04)
        #expect(!adaptive.highRange)
        feed(820,0.20)
        #expect(adaptive.highRange && adaptive.sdrBlend < 1)
        feed(480,0.5)
        #expect(adaptive.highRange)
        feed(480,1.6)
        #expect(!adaptive.highRange)
    }

    @Test func dynamicCutsAndFades() {
        let engine = SmoothingEngine()
        var config = SmoothingConfig(enabled: true, timeMs: 220)
        config.adaptive = true
        engine.setFloatingTarget([10,10,10])
        #expect(engine.step(now: 1, config: config) == [10,10,10])
        engine.setFloatingTarget([10.6,10.6,10.6])
        #expect(engine.step(now: 1.05, config: config) == [10,10,10])
        engine.setFloatingTarget([220,220,220])
        #expect((engine.step(now: 1.1, config: config)?.first ?? 0) > 185)
        engine.setFloatingTarget([0,0,0])
        for i in 1...150 { _ = engine.step(now: 1.1+Double(i)*0.05, config: config) }
        #expect(engine.step(now: 10, config: config) == [0,0,0])
    }

    @Test @MainActor func preserveExternalOffWhileStarting() async throws {
        let proof = DDPFirstFrameEvidence(localSourceIP: nil)
        let off = WLEDRealtimeState(isOn: false,liveOverride: 0,udpSync: nil,wasLive: true,liveMode: "DDP")
        var sentOn = false
        do {
            try await WLEDJSONClient.confirmDDPAndEnablePower(attempts: 1, allowPowerOn: false,
                sentFrame: { proof }, read: { off }, powerOn: { sentOn = true }, wait: {}, checkCurrent: {})
            Issue.record("External off was ignored")
        } catch WLEDJSONError.externalOff {}
        #expect(!sentOn)
    }

    @Test func invalidMappedSettings() {
        var cfg = AppConfig()
        cfg.instances[0].wled.segments = [.init(id: 1),.init(id: 1)]
        #expect(throws: AppConfig.ConfigIOError.self) { try cfg.validate() }
        cfg.instances[0].wled.segments = []
        cfg.instances[0].wled.policy = SourcePolicy()
        cfg.instances[0].wled.policy?.externalSeconds = -2
        #expect(throws: AppConfig.ConfigIOError.self) { try cfg.validate() }
    }
}
