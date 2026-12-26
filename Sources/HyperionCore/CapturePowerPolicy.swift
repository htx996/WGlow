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

    var allInhibitorsCleared: Bool {
        !locked && !displayAsleep && !systemAsleep && !sessionInactive
    }

    func shouldSuspend(policy: CapturePowerPolicy) -> Bool {
        sessionInactive || (locked && policy.suspendOnLock)
            || (displayAsleep && policy.suspendOnDisplaySleep)
            || (systemAsleep && policy.suspendOnSystemSleep)
    }

    mutating func observe(_ event: Event, input: [UInt32]) {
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
        pendingResume = false
        baseline.removeAll()
        unlockedSinceSuspend = false
    }

    /// No new input means no automatic wake, even when the display wakes without locking.
    func mayResume(policy: CapturePowerPolicy, sessionReady: Bool, displayReady: Bool, input: [UInt32]) -> Bool {
        pendingResume && policy.resumeAfterWake && allInhibitorsCleared
            && sessionReady && displayReady && (unlockedSinceSuspend || input != baseline)
    }
}
