import Foundation
import Testing
@testable import HyperionCore

@Suite("Capture power and notification wake")
struct CapturePowerPolicyTests {
    let policy = CapturePowerPolicy()
    let before: [UInt32] = [12, 7, 20]
    let after: [UInt32] = [13, 7, 20]

    @Test("Default WLED stop and quit are off; legacy config migrates with same defaults")
    func defaultAndMigration() throws {
        #expect(policy.onStop == .turnOff && policy.onQuit == .turnOff)
        #expect(policy.suspendOnLock && policy.suspendOnDisplaySleep && policy.suspendOnSystemSleep)
        #expect(policy.resumeAfterWake)
        let data = try JSONEncoder().encode(AppConfig())
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "powerPolicy")
        legacy["autoStartCaptureOnLaunch"] = false
        let imported = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(imported.powerPolicy == policy)
        #expect(!imported.autoStartCaptureOnLaunch)
    }

    @Test("Independent stop and quit policies round-trip")
    func settingsRoundTrip() throws {
        var config = AppConfig()
        config.powerPolicy.onStop = .restorePreviousPower
        config.powerPolicy.onQuit = .keepOn
        config.powerPolicy.suspendOnLock = false
        config.powerPolicy.resumeAfterWake = false
        #expect(try AppConfig.importJSONData(config.exportJSONData()) == config)
    }

    @Test("WLED power-off clears live and restores sync without changing segments or brightness")
    func releasePolicy() {
        for prior in [true, false] {
            let original = WLEDRealtimeState(isOn: prior, liveOverride: 1,
                udpSync: WLEDUDPSyncState(send: true, recv: false), wasLive: false)
            let off = WLEDJSONClient.releaseLiveStreamPayload(original: original, power: .turnOff)
            #expect(off["on"] as? Bool == false)
            #expect(off["live"] as? Bool == false)
            #expect(off["tt"] as? Int == 0)
            #expect(off["lor"] as? Int == 1)
            #expect((off["udpn"] as? [String: Bool]) == ["send": true, "recv": false])
            #expect(off["seg"] == nil && off["bri"] == nil)
            #expect(WLEDJSONClient.releaseLiveStreamPayload(original: original, power: .restorePreviousPower)["on"] as? Bool == prior)
            #expect(WLEDJSONClient.releaseLiveStreamPayload(original: original, power: .keepOn)["on"] as? Bool == true)
        }
    }

    @Test("Late sleep or quit wins over an earlier in-flight release if the final power differs")
    func lateStopCorrection() {
        #expect(WLEDReleasePower.restorePreviousPower.requiresCorrection(to: .turnOff, previous: true, newerStop: true))
        #expect(!WLEDReleasePower.restorePreviousPower.requiresCorrection(to: .turnOff, previous: false, newerStop: true))
        #expect(!WLEDReleasePower.keepOn.requiresCorrection(to: .turnOff, previous: true, newerStop: false))
        #expect(!WLEDReleasePower.turnOff.requiresCorrection(to: .turnOff, previous: true, newerStop: true))
    }

    @Test("A notification waking a locked display cannot resume even with new HID input")
    func lockedNotificationWake() {
        var gate = CapturePowerGate()
        gate.observe(.lock(true), input: before)
        gate.rememberResume(input: before)
        gate.observe(.displaySleep(true), input: before)
        gate.observe(.displaySleep(false), input: before)
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: before))
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
        gate.observe(.lock(false), input: before)
        #expect(gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: before))
    }

    @Test("Even when password is disabled display wake alone does not resume")
    func unlockedDisplayNotificationWake() {
        var gate = CapturePowerGate()
        gate.observe(.displaySleep(true), input: before)
        gate.rememberResume(input: before)
        gate.observe(.displaySleep(false), input: before)
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: before))
        #expect(gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
    }

    @Test("System sleep, display sleep, session inactivity and lock are independent blockers")
    func overlappingBlockers() {
        var gate = CapturePowerGate()
        gate.observe(.systemSleep(true), input: before)
        gate.rememberResume(input: before)
        gate.observe(.displaySleep(true), input: before)
        gate.observe(.lock(true), input: before)
        gate.observe(.inactiveSession(true), input: before)
        gate.observe(.systemSleep(false), input: after)
        gate.observe(.lock(false), input: after)
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
        gate.observe(.displaySleep(false), input: after)
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
        gate.observe(.inactiveSession(false), input: after)
        #expect(!gate.mayResume(policy: policy, sessionReady: false, displayReady: true, input: after))
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: false, input: after))
        #expect(gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
    }

    @Test("A new sleep invalidates an earlier unlock and stale input")
    func repeatedSleep() {
        var gate = CapturePowerGate()
        gate.observe(.lock(true), input: before)
        gate.rememberResume(input: before)
        gate.observe(.lock(false), input: after)
        #expect(gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
        gate.observe(.displaySleep(true), input: after)
        gate.observe(.displaySleep(false), input: after)
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
    }

    @Test("Manual stop, disabled resume and opt-out of lock suspension are respected")
    func cancellationAndOptOut() {
        var gate = CapturePowerGate()
        gate.observe(.lock(true), input: before)
        #expect(gate.shouldSuspend(policy: policy))
        var custom = policy
        custom.suspendOnLock = false
        #expect(!gate.shouldSuspend(policy: custom))
        gate.rememberResume(input: before)
        gate.observe(.lock(false), input: after)
        custom.resumeAfterWake = false
        #expect(!gate.mayResume(policy: custom, sessionReady: true, displayReady: true, input: after))
        gate.cancelResume()
        #expect(!gate.mayResume(policy: policy, sessionReady: true, displayReady: true, input: after))
        #expect(!gate.pendingResume)
    }
}
