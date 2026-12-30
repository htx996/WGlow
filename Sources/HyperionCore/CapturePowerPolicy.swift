import Foundation

/// WLED releases only fields owned by WGlow; this selects the final power state.
public enum WLEDReleasePower: String, Codable, CaseIterable, Identifiable, Sendable {
    case turnOff, restorePreviousPower, keepOn

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .turnOff: return "关闭灯带"
        case .restorePreviousPower: return "恢复接管前电源"
        case .keepOn: return "保持灯带开启"
        }
    }

    /// An in-flight older release may need a corrective release for a newer explicit stop.
    func requiresCorrection(to requested: WLEDReleasePower, previous: Bool, newerStop: Bool) -> Bool {
        newerStop && finalPower(previous: previous) != requested.finalPower(previous: previous)
    }

    func finalPower(previous: Bool) -> Bool {
        switch self {
        case .turnOff: return false
        case .restorePreviousPower: return previous
        case .keepOn: return true
        }
    }
}

public struct CapturePowerPolicy: Codable, Equatable, Sendable {
    public var onStop: WLEDReleasePower = .turnOff
    public var onQuit: WLEDReleasePower = .turnOff
    public var suspendOnLock = true
    public var suspendOnDisplaySleep = true
    public var suspendOnSystemSleep = true
    public var resumeAfterWake = true

    public init() {}
}

/// Independently tracks the four OS inhibitors. A display wake is not proof of user presence.
struct CapturePowerGate {
    enum Event: Equatable {
        case lock(Bool), displaySleep(Bool), systemSleep(Bool), inactiveSession(Bool)
    }

    private(set) var locked = false
    private(set) var displayAsleep = false
    private(set) var systemAsleep = false
    private(set) var sessionInactive = false
    private(set) var pendingResume = false
    private var baseline: [UInt32] = []
    private var unlockedSinceSuspend = false
    private var confirmingWake = false

    // Only explicit unlock can skip the debounce for ordinary display wakes.
    var firstWakeCheckDelay: UInt64 {
        unlockedSinceSuspend ? 0 : 650_000_000
    }

    func nextWakeCheckDelay(previous: UInt64, ready: Bool) -> UInt64 {
        // Preserve two separate observations before recovering a missed workspace event.
        if confirmingWake { return unlockedSinceSuspend ? 250_000_000 : 1_200_000_000 }
        if ready { return 1_200_000_000 }
        // Loginwindow can announce unlock slightly before the console/display is usable.
        return min(15_000_000_000, max(80_000_000, previous * 2))
    }

    var allInhibitorsCleared: Bool {
        !locked && !displayAsleep && !systemAsleep && !sessionInactive
    }

    func shouldSuspend(policy: CapturePowerPolicy) -> Bool {
        sessionInactive || (locked && policy.suspendOnLock)
            || (displayAsleep && policy.suspendOnDisplaySleep)
            || (systemAsleep && policy.suspendOnSystemSleep)
    }

    mutating func observe(_ event: Event, input: [UInt32]) {
        confirmingWake = false
        let newInhibitor: Bool
        switch event {
        case .lock(let value):
            newInhibitor = value && !locked
            locked = value
            if !value && pendingResume { unlockedSinceSuspend = true }
        case .displaySleep(let value):
            newInhibitor = value && !displayAsleep
            displayAsleep = value
        case .systemSleep(let value):
            newInhibitor = value && !systemAsleep
            systemAsleep = value
        case .inactiveSession(let value):
            newInhibitor = value && !sessionInactive
            sessionInactive = value
        }
        if newInhibitor && pendingResume {
            baseline = input
            unlockedSinceSuspend = false
        }
    }

    mutating func rememberResume(input: [UInt32]) {
        guard !pendingResume else { return }
        pendingResume = true
        baseline = input
        unlockedSinceSuspend = false
    }

    mutating func cancelResume() {
        confirmingWake = false
        pendingResume = false
        baseline.removeAll()
        unlockedSinceSuspend = false
    }

    /// Lost workspace notifications must not strand a pending resume. A lock
    /// latch, however, can only be cleared by an explicit unlock event.
    mutating func reconcileWake(policy: CapturePowerPolicy, sessionReady: Bool,
                                displayReady: Bool, input: [UInt32]) -> Bool {
        guard pendingResume, policy.resumeAfterWake, !locked, sessionReady, displayReady,
              unlockedSinceSuspend || input != baseline else {
            confirmingWake = false
            return false
        }
        if !allInhibitorsCleared {
            // Do not overrule a sleep transition on a single, possibly stale snapshot.
            guard confirmingWake else {
                confirmingWake = true
                return false
            }
            displayAsleep = false
            systemAsleep = false
            sessionInactive = false
        }
        confirmingWake = false
        return mayResume(policy: policy, sessionReady: sessionReady, displayReady: displayReady, input: input)
    }

    /// No new input means no automatic wake, even when the display wakes without locking.
    func mayResume(policy: CapturePowerPolicy, sessionReady: Bool, displayReady: Bool, input: [UInt32]) -> Bool {
        pendingResume && policy.resumeAfterWake && allInhibitorsCleared
            && sessionReady && displayReady && (unlockedSinceSuspend || input != baseline)
    }
}
