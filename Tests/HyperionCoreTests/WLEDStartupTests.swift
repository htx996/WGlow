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

    @Test("First visible frame primes both smoothing modes without a startup brightness ramp")
    func initialBrightness() {
        for mode in SmoothingMode.allCases {
            let engine = SmoothingEngine()
            let config = SmoothingConfig(enabled: true, timeMs: 140, minOutputValue: 5, mode: mode)
            var output: [UInt8] = []

            // An old or not-yet-sent dark frame must not become the visible startup baseline.
            engine.setTarget([10, 20, 30])
            _ = engine.step(now: 1, config: config, into: &output)
            engine.setTarget([60, 100, 150])
            _ = engine.step(now: 1.02, config: config, into: &output)
            let first: [UInt8] = [180, 3, 240]
            let expected: [UInt8] = [180, 0, 240]

            #expect(engine.prime(first, now: 2, config: config, into: &output))
            #expect(output == expected)
            for tick in 1...10 {
                let result = engine.step(now: 2 + Double(tick) * 0.02, config: config, into: &output)
                #expect(result.hasData && !result.didChange)
                #expect(output == expected)
            }

            // Real screen changes still use the configured normal smoothing.
            engine.setTarget([20, 0, 40])
            _ = engine.step(now: 2.22, config: config, into: &output)
            #expect(output[0] > 20 && output[0] < 180)
            #expect(output[2] > 40 && output[2] < 240)
        }
    }

    @MainActor @Test func wakeReadRetriesTimeoutOnceBeforeAnyWrite() async throws {
        var reads = 0
        var checks = 0
        _ = try await WLEDJSONClient.prepareRealtimeSnapshot(
            allowTakeover: false, retryWakeTimeout: true,
            read: {
                reads += 1
                if reads == 1 { throw URLError(.timedOut) }
                return state(live: false)
            },
            clear: { Issue.record("unexpected write") }, wait: {},
            checkCurrent: { checks += 1 })
        #expect(reads == 2 && checks == 2)
    }

    @MainActor @Test func wakeReadStopsOnCancellationOrRepeatedFailure() async throws {
        for (retry, cancel, failure, expected) in [
            (true, true, URLError.Code.timedOut, 1), (true, false, .timedOut, 2),
            (false, false, .timedOut, 1), (true, false, .cannotFindHost, 1)
        ] {
            var reads = 0
            do {
                _ = try await WLEDJSONClient.prepareRealtimeSnapshot(
                    allowTakeover: false, retryWakeTimeout: retry,
                    read: { reads += 1; throw URLError(failure) },
                    clear: { Issue.record("unexpected write") }, wait: {},
                    checkCurrent: { if cancel { throw CancellationError() } })
                Issue.record("unexpected success")
            } catch is CancellationError { #expect(cancel) }
            catch let error as URLError { #expect(!cancel && error.code == failure) }
            #expect(reads == expected)
        }
    }

    @MainActor @Test func firstFrameCheckUsesBoundedLocalWait() async throws {
        for frameAt in [40_000_000, 500_000_000] {
            var elapsed: UInt64 = 0
            try await WLEDJSONClient.waitForFirstFrame(
                sentFrame: { elapsed >= UInt64(frameAt) ? evidence : nil },
                sleep: { elapsed += $0 })
            #expect(elapsed == (frameAt == 40_000_000 ? 50_000_000 : 200_000_000))
        }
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

    private func snapshot(mask: UInt8 = 0, send: Bool = false, lor: Int = 0,
                          mac: String? = "A1:B2:C3:D4:E5:F6", source: String? = nil) -> WLEDRealtimeState {
        WLEDRealtimeState(isOn: true, liveOverride: lor,
                          udpSync: .init(send: send, recv: mask != 0, receiveGroups: mask),
                          wasLive: source != nil, liveMode: source == nil ? nil : "DDP",
                          liveSourceIP: source, deviceID: mac)
    }

    @Test("Modern WLED temporarily clears only known receive groups and preserves their exact mask")
    func receiveGroups() throws {
        let data = Data(#"{"state":{"on":false,"lor":1,"udpn":{"send":true,"recv":true,"rgrp":165}},"info":{"live":false,"mac":"A1:B2:C3:D4:E5:F6"}}"#.utf8)
        let original = try WLEDJSONClient.parseRealtimeState(data: data)
        #expect(original.deviceID == "a1b2c3d4e5f6")
        #expect(original.udpSync?.receiveGroups == 165)
        let prepare = WLEDJSONClient.resumeLiveStreamPayload(disableGroups: true)
        #expect((prepare["udpn"] as? [String: Any])?["rgrp"] as? Int == 0)
        let old = WLEDJSONClient.resumeLiveStreamPayload()
        #expect((old["udpn"] as? [String: Any])?["rgrp"] == nil)
        let record = WLEDRecoveryRecord(server: .init(), original: original)
        let result = try record.restoration(current: snapshot())
        let udp = try #require(result["udpn"] as? [String: Any])
        #expect(udp["rgrp"] as? Int == 165)
        #expect(udp["send"] as? Bool == true)
        #expect(udp["sgrp"] == nil && udp["nn"] as? Bool == true)
        #expect(result["lor"] as? Int == 1)
        #expect(Set(result.keys) == ["lor", "udpn"])
    }

    @Test("Crash recovery will not write to an unknown or replacement controller or any active input")
    func protectedRecovery() async throws {
        let record = WLEDRecoveryRecord(server: .init(), original: snapshot(mask: 5))
        for now in [snapshot(mac: nil), snapshot(mac: "1234567890ab"), snapshot(source: "192.0.2.1")] {
            var writes = 0
            do {
                try await record.recover(read: { now }, write: { _ in writes += 1 })
                Issue.record("Unverified device accepted")
            } catch is WLEDRecoveryError {}
            #expect(writes == 0)
        }
        let unknown = WLEDRecoveryRecord(server: .init(), original: snapshot(mac: nil))
        #expect(throws: WLEDRecoveryError.self) { try unknown.restoration(current: snapshot(mac: nil)) }
    }

    @Test("Normal release checks source and applies the requested power policy")
    func releaseOwnedSource() throws {
        let record = WLEDRecoveryRecord(server: .init(), original: snapshot(mask: 1))
        let now = snapshot(source: "192.0.2.1")
        #expect(throws: WLEDRecoveryError.self) {
            try record.restoration(current: now, power: .turnOff, localIP: "192.0.2.2")
        }
        let off = try record.restoration(current: now, power: .turnOff, localIP: "192.0.2.1")
        #expect(off["on"] as? Bool == false)
        #expect(off["live"] as? Bool == false)
        #expect(off["tt"] as? Int == 0)
        #expect((off["udpn"] as? [String: Any])?["rgrp"] as? Int == 1)
    }

    @Test("External group changes survive recovery and already restored sessions send nothing")
    func preserveExternalChanges() async throws {
        var record = WLEDRecoveryRecord(server: .init(), original: snapshot(mask: 3))
        let now = snapshot(mask: 128, send: true, lor: 2)
        try await record.recover(read: { now }, write: { _ in Issue.record("Unexpected state write") })
        record.usedEffect = true
        let result = try record.restoration(current: now)
        #expect(result["lor"] as? Int == 0)
        #expect(result["udpn"] == nil)
    }

    @Test("A successful HTTP response requires readback before clearing interrupted state")
    func readbackRequired() async throws {
        let record = WLEDRecoveryRecord(server: .init(), original: snapshot(mask: 9))
        var reads = 0
        var writes = 0
        try await record.recover(read: {
            reads += 1
            return reads == 1 ? snapshot() : snapshot(mask: 9)
        }, write: { _ in writes += 1 })
        #expect(reads == 2 && writes == 1)
        do {
            try await record.recover(read: { snapshot() }, write: { _ in })
            Issue.record("Ignored write accepted")
        } catch WLEDRecoveryError.incomplete {}
    }

    @Test("Recovery journal survives relaunch and locks out concurrent app copies")
    func journalRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let record = WLEDRecoveryRecord(server: .init(host: "lamp.local", httpPort: 8080), original: snapshot(mask: 255))
        do {
            let store = try WLEDRecoveryStore(directory: dir)
            try store.save(record, for: id)
            _ = withExtendedLifetime(store) {
                #expect(throws: WLEDRecoveryError.self) { try WLEDRecoveryStore(directory: dir) }
            }
        }
        do {
            let store = try WLEDRecoveryStore(directory: dir)
            #expect(store.records[id] == record)
            #expect(record.matches(.init(host: "LAMP.local", httpPort: 8080)))
            try store.save(nil, for: id)
        }
        let empty = try WLEDRecoveryStore(directory: dir)
        #expect(empty.records.isEmpty)
    }

    @Test("Running output yields only on a positive interruption signal")
    func monitorOwnership() {
        let record = WLEDRecoveryRecord(server: .init(), original: snapshot(mask: 1))
        let ourIP = "192.0.2.1"
        #expect(record.interruption(snapshot(source: ourIP), localIP: ourIP) == nil)
        #expect(record.interruption(snapshot(), localIP: ourIP) == nil)
        #expect(record.interruption(snapshot(source: "192.0.2.2"), localIP: ourIP) != nil)
        #expect(record.interruption(snapshot(lor: 2), localIP: ourIP) != nil)
        let off = WLEDRealtimeState(isOn: false, liveOverride: 0, udpSync: nil, wasLive: false,
                                    deviceID: "a1b2c3d4e5f6")
        #expect(record.interruption(off, localIP: ourIP) != nil)
    }

    @Test("An offline receiver keeps its journal and receives no writes")
    func offlineRecovery() async throws {
        let record = WLEDRecoveryRecord(server: .init(), original: snapshot(mask: 9))
        do {
            try await record.recover(read: { throw URLError(.timedOut) }, write: { _ in Issue.record("Unexpected POST") })
            Issue.record("Timeout was swallowed")
        } catch let failure as URLError {
            #expect(failure.code == .timedOut)
        }
    }
}
