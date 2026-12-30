import Foundation
import Testing
@testable import HyperionCore

@Suite("Wake recovery")
struct WakeRecoveryTests {
    typealias Event = CapturePowerGate.Event
    let policy = CapturePowerPolicy()
    let before: [UInt32] = [3, 4]
    let after: [UInt32] = [3, 5]

    func paused(_ events: [Event]) -> CapturePowerGate {
        var gate = CapturePowerGate()
        for event in events {
            gate.observe(event, input: before)
            gate.rememberResume(input: before)
        }
        return gate
    }

    func ready(_ gate: inout CapturePowerGate, session: Bool = true, display: Bool = true,
               input: [UInt32]? = nil, using custom: CapturePowerPolicy? = nil) -> Bool {
        gate.reconcileWake(policy: custom ?? policy, sessionReady: session, displayReady: display, input: input ?? after)
    }

    @Test func allDeliveryOrdersAndMissingEvents() {
        func permutations(_ events: [Event]) -> [[Event]] {
            if events.isEmpty { return [[]] }
            return events.flatMap { e in permutations(events.filter { $0 != e }).map { [e] + $0 } }
        }
        let stops: [Event] = [.lock(true), .displaySleep(true), .systemSleep(true), .inactiveSession(true)]
        let starts: [Event] = [.lock(false), .displaySleep(false), .systemSleep(false), .inactiveSession(false)]
        let wakes = permutations(starts)
        for events in permutations(stops) {
            let pending = paused(events)
            for releases in wakes {
                var gate = pending
                for e in releases { gate.observe(e, input: after) }
                #expect(ready(&gate))
                for omitted in releases {
                    var g = pending
                    for e in releases where e != omitted { g.observe(e, input: after) }
                    #expect(!ready(&g))
                    if omitted == .lock(false) {
                        #expect(!ready(&g))
                        #expect(g.locked)
                        // Independent unlock notification.
                        g.observe(.lock(false), input: after)
                    }
                    #expect(ready(&g))
                }
            }
        }
    }

    @Test func fastChecksRequireExplicitUnlockAndStableSession() {
        var gate = paused([.lock(true), .displaySleep(true)])
        #expect(gate.firstWakeCheckDelay == 650_000_000)
        gate.observe(.lock(false), input: before)
        #expect(gate.firstWakeCheckDelay == 0)
        #expect(!ready(&gate, session: false))
        #expect(gate.nextWakeCheckDelay(previous: 0, ready: false) == 80_000_000)
        #expect(!ready(&gate, input: before))
        #expect(gate.nextWakeCheckDelay(previous: 80_000_000, ready: true) == 250_000_000)
        #expect(ready(&gate, input: before))
        gate.observe(.lock(true), input: after)
        #expect(!ready(&gate))
        #expect(gate.firstWakeCheckDelay > 0)
    }

    @Test func displayWakeKeepsDebounceAndBackoff() {
        var gate = paused([.displaySleep(true)])
        gate.observe(.displaySleep(false), input: before)
        #expect(gate.firstWakeCheckDelay == 650_000_000)
        #expect(!ready(&gate, input: before))
        #expect(gate.nextWakeCheckDelay(previous: 650_000_000, ready: true) == 1_200_000_000)
        #expect(gate.nextWakeCheckDelay(previous: 15_000_000_000, ready: false) == 15_000_000_000)
        #expect(ready(&gate))
    }

    @Test func unstableSessionRestartsConfirmation() {
        var g = paused([.systemSleep(true), .displaySleep(true), .inactiveSession(true)])
        for _ in 0..<10 {
            #expect(!ready(&g, input: before))
        }
        #expect(!ready(&g))
        #expect(!ready(&g, session: false))
        #expect(!ready(&g))
        #expect(!ready(&g, display: false))
        #expect(!ready(&g))
        #expect(ready(&g))
    }

    @Test func unlockWithoutHIDAndImmediateRelock() {
        var g = paused([.lock(true), .systemSleep(true)])
        g.observe(.lock(false), input: before)
        #expect(!ready(&g, input: before))
        var relocked = g
        relocked.observe(.lock(true), input: before)
        #expect(!ready(&relocked))
        #expect(!ready(&relocked))
        #expect(ready(&g, input: before))
    }

    @Test func stopAndOptOutDuringConfirmation() {
        var g = paused([.displaySleep(true)])
        #expect(!ready(&g))
        var disabled = policy
        disabled.resumeAfterWake = false
        #expect(!ready(&g, using: disabled))
        #expect(!ready(&g))
        g.cancelResume()
        #expect(!ready(&g))
        #expect(!ready(&g))
        #expect(g.displayAsleep)
    }

    @MainActor @Test func controllerCancelsQueuedResumeOnStop() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try WLEDRecoveryStore(directory: directory)
        let local = LEDInstanceConfig(wled: .init(host: "127.0.0.1", httpPort: 1))
        let controller = AppController(config: AppConfig(instances: [local]), recoveryStore: journal)
        await controller.handlePowerEvent(.lock(true))
        await controller.startCapture()
        #expect(controller.isWaitingForResume && !controller.captureRequested)
        await controller.handlePowerEvent(.lock(false))
        await controller.handlePowerEvent(.lock(true))
        #expect(controller.isWaitingForResume && !controller.isCapturing)
        await controller.handlePowerEvent(.lock(false))
        await controller.stopCapture()
        try await Task.sleep(nanoseconds: 850_000_000)
        #expect(!controller.isWaitingForResume && !controller.captureRequested && !controller.isCapturing)
        #expect(journal.records.isEmpty)
    }

    @Test func boundedRecoveryThenNormalBackoff() {
        let plan = WakeRecovery(startedAt: 100)
        #expect(plan.deferDiscovery(at: 107))
        #expect(!plan.deferDiscovery(at: 108))
        #expect(plan.fastRead(at: 111))
        #expect(!plan.fastRead(at: 112))
        #expect(plan.retryDelay(at: 101, normal: 2) == 1)
        #expect(plan.retryDelay(at: 113, normal: 4) == 2)
        #expect(plan.retryDelay(at: 135, normal: 16) == 3)
        #expect(plan.retryDelay(at: 145, normal: 30) == 30)
        #expect(plan.retryDelay(at: 135, normal: 1) == 1)
    }

    private let second: UInt64 = 1_000_000_000
    private let black = FrameSample(hdr: false, pixels: .zero)
    private let white = FrameSample(hdr: false, pixels: .init(repeating: 0x00ffffff))

    @Test func staticDesktopAndCursorDoNotRestart() throws {
        let watch = CaptureWatchdog(now: 0)
        watch.received(black, at: second)
        for t in 2...120 {
            watch.received(nil, at: UInt64(t) * second)
            #expect(watch.beginProbe(at: UInt64(t) * second) == nil)
        }
        let token = try #require(watch.beginProbe(at: 126 * second))
        #expect(!watch.stalled(since: token, comparedWith: nil))
        #expect(!watch.stalled(since: token, comparedWith: black))
        var cursor = SIMD16<UInt32>(repeating: 0xff010101)
        cursor[0] = 0xffffffff
        #expect(!watch.stalled(since: token, comparedWith: FrameSample(hdr: false, pixels: cursor)))
        #expect(watch.beginProbe(at: 155 * second) == nil)
        #expect(watch.beginProbe(at: 156 * second) != nil)
    }

    @Test func firstFrameAndStaleProbe() throws {
        let watch = CaptureWatchdog(now: 0)
        watch.received(nil, at: 5 * second)
        let stamp = try #require(watch.beginProbe(at: 6 * second))
        #expect(watch.stalled(since: stamp, comparedWith: black))
        watch.received(white, at: 7 * second)
        #expect(!watch.stalled(since: stamp, comparedWith: black))
        #expect(watch.beginProbe(at: 12 * second) == nil)
        let next = try #require(watch.beginProbe(at: 13 * second))
        #expect(watch.stalled(since: next, comparedWith: black))
    }

    @Test func paddedRowsAndPQ() {
        let bytes = [UInt32](repeating: 0x3ff00000, count: 12 * 9)
        let sample = bytes.withUnsafeBytes {
            FrameSample(base: $0.baseAddress!, width: 9, height: 9, rowBytes: 48, hdr: true)
        }
        #expect(sample.differs(from: FrameSample(hdr: true, pixels: .zero)))
        #expect(!sample.differs(from: black))
        #expect(!sample.differs(from: FrameSample(hdr: true, pixels: .init(repeating: 0xfff00000))))
    }
}
