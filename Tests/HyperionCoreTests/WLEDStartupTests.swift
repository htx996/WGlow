import Foundation
import Testing
@testable import HyperionCore

@Suite("Flash-free WLED startup")
struct WLEDStartupTests {
    let evidence = DDPFirstFrameEvidence(localSourceIP: "192.168.2.10")

    func state(on: Bool = false, live: Bool = true, mode: String? = "DDP",
               source: String? = "192.168.2.10", override: Int = 0) -> WLEDRealtimeState {
        WLEDRealtimeState(isOn: on, liveOverride: override, udpSync: nil,
                          wasLive: live, liveMode: mode, liveSourceIP: source)
    }

    @Test("Startup prepares receiver without power, old preset or infinite live lock")
    func preparationAndPowerPayloads() {
        let prepare = WLEDJSONClient.resumeLiveStreamPayload()
        #expect(prepare["on"] == nil && prepare["live"] == nil && prepare["bri"] == nil && prepare["seg"] == nil)
        #expect(prepare["lor"] as? Int == 0)
        let power = WLEDJSONClient.confirmedDDPPowerPayload()
        #expect(power["on"] as? Bool == true)
        #expect(power["tt"] as? Int == 0)
        #expect(power["live"] == nil && power["seg"] == nil && power["bri"] == nil)
    }

    @Test("No locally completed first frame means no HTTP power-on")
    @MainActor
    func noLocalFrame() async throws {
        var operations: [String] = []
        do {
            try await WLEDJSONClient.confirmDDPAndEnablePower(
                attempts: 2, sentFrame: { nil },
                read: { operations.append("read"); return state() },
                powerOn: { operations.append("on") },
                wait: { operations.append("wait") }, checkCurrent: {})
            Issue.record("Expected ddpNotConfirmed")
        } catch WLEDJSONError.ddpNotConfirmed {}
        #expect(operations == ["wait"])
    }

    @Test("Power command follows actual DDP confirmation, not just UDP send")
    @MainActor
    func confirmThenPowerOn() async throws {
        var reads = 0
        var operations: [String] = []
        try await WLEDJSONClient.confirmDDPAndEnablePower(
            attempts: 3, sentFrame: { evidence },
            read: {
                reads += 1
                operations.append("read")
                return state(live: reads > 1)
            },
            powerOn: { operations.append("on") }, wait: { operations.append("wait") },
            checkCurrent: {})
        #expect(operations == ["read", "wait", "read", "on"])
    }

    @Test("Already-on WLED needs no additional power command")
    @MainActor
    func alreadyOn() async throws {
        var writes = 0
        try await WLEDJSONClient.confirmDDPAndEnablePower(
            attempts: 1, sentFrame: { evidence }, read: { state(on: true) },
            powerOn: { writes += 1 }, wait: {}, checkCurrent: {})
        #expect(writes == 0)
    }

    @Test("Foreign source or non-DDP mode is not accepted for power-on")
    @MainActor
    func otherSource() async throws {
        for foreign in [state(source: "192.168.2.99"), state(mode: "Hyperion")] {
            var writes = 0
            do {
                try await WLEDJSONClient.confirmDDPAndEnablePower(
                    attempts: 1, sentFrame: { evidence }, read: { foreign },
                    powerOn: { writes += 1 }, wait: {}, checkCurrent: {})
                Issue.record("Expected differentRealtimeSource")
            } catch WLEDJSONError.differentRealtimeSource {}
            #expect(writes == 0)
        }
    }

    @Test("Unconfirmed DDP or live override does not trigger a blind power-on")
    @MainActor
    func unconfirmedOrOverridden() async throws {
        for unconfirmed in [state(live: false), state(mode: nil), state(override: 2)] {
            var writes = 0
            do {
                try await WLEDJSONClient.confirmDDPAndEnablePower(
                    attempts: 2, sentFrame: { evidence }, read: { unconfirmed },
                    powerOn: { writes += 1 }, wait: {}, checkCurrent: {})
                Issue.record("Expected ddpNotConfirmed")
            } catch WLEDJSONError.ddpNotConfirmed {}
            #expect(writes == 0)
        }
    }

    @Test("Stop during HTTP confirmation invalidates pending power-on")
    @MainActor
    func cancellation() async throws {
        var current = true
        var writes = 0
        do {
            try await WLEDJSONClient.confirmDDPAndEnablePower(
                attempts: 1, sentFrame: { evidence },
                read: { current = false; return state() },
                powerOn: { writes += 1 }, wait: {},
                checkCurrent: { if !current { throw CancellationError() } })
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(writes == 0)
    }

    @Test("Reconnect invalidates previous send evidence even with the same address")
    @MainActor
    func reconnectInvalidatesEvidence() async throws {
        var current = evidence
        var writes = 0
        do {
            try await WLEDJSONClient.confirmDDPAndEnablePower(
                attempts: 1, sentFrame: { current },
                read: { current = DDPFirstFrameEvidence(localSourceIP: evidence.localSourceIP); return state() },
                powerOn: { writes += 1 }, wait: {}, checkCurrent: {})
            Issue.record("Expected ddpNotConfirmed")
        } catch WLEDJSONError.ddpNotConfirmed {}
        #expect(writes == 0)
    }

    @Test("WLED state parser extracts DDP mode and source IP")
    func parseDDPState() throws {
        let data = Data(#"{"state":{"on":false,"lor":0},"info":{"live":true,"lm":"DDP","lip":"192.168.2.10"}}"#.utf8)
        let decoded = try WLEDJSONClient.parseRealtimeState(data: data)
        #expect(decoded.wasLive && !decoded.isOn)
        #expect(decoded.liveMode == "DDP" && decoded.liveSourceIP == "192.168.2.10")
    }
}
