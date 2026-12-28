import Foundation
import Network

public struct SourcePolicy: Equatable, Codable, Sendable {
    public var screen = 100
    public var manual = 150
    public var locator = 200
    public var manualSeconds = 0
    public var externalSeconds = 0
    public init() {}
    var valid: Bool {
        [screen,manual,locator].allSatisfy { (1...255).contains($0) }
            && [manualSeconds,externalSeconds].allSatisfy { (0...3600).contains($0) }
    }

    func winner(screen active: Bool, manual held: Bool, locator locating: Bool) -> WLEDSource {
        if locating && (!held || locator >= manual) && (!active || locator >= screen) { return .locator }
        if held && (!active || manual >= screen) { return .manual }
        return active ? .screen : .idle
    }

    // Automatic resumption never turns on a device or clears a foreign override.
    func canResume(external: Bool, since: Double?, now: Double, state: WLEDRealtimeState) -> Bool {
        let timeout = external ? externalSeconds : manualSeconds
        guard timeout > 0, let since, now - since >= Double(timeout), state.isOn, !state.wasLive else { return false }
        return !external || (state.liveOverride ?? 0) == 0
    }
}

struct DeviceObservation {
    var prior: WLEDRealtimeState
    var observed = ProcessInfo.processInfo.systemUptime
    var holdSince: Double?
    var misses = 0
    var missingLive = 0

    func restarted(_ state: WLEDRealtimeState, now: Double) -> Bool {
        guard let before = prior.uptime, let after = state.uptime else { return false }
        // A repeated sample can be cached or quantized. A reboot must either
        // reduce uptime or leave it shorter than the gap between observations.
        return after < before || (after != before && Double(after) + 3 < now - observed)
    }

    func changedScene(_ state: WLEDRealtimeState, targets: [Int]) -> Bool {
        if let preset = state.preset, preset > 0 && prior.preset != preset { return true }
        return targets.contains { id in
            guard let old = prior.segments?.first(where: { $0.id == id }),
                  let new = state.segments?.first(where: { $0.id == id }) else { return false }
            return old.effect != new.effect || old.color != new.color
        }
    }
}

/// Only typed events and per-launch ordinals enter the export. Never interpolate
/// network errors, payloads, display names, user labels or endpoint addresses.
struct HealthLog {
    enum Event: String {
        case suspend, wakeConfirmed, wakeReconciled, wakeRetry, captureStalled
        case start, stop, displaysPending, connecting, captureFailed, ddpConfirmed, retry
        case offline, pathChanged, rediscovered, deviceRestart, sourceYield, manual, resume
        case websocket, polling, identityRejected, releaseFailed, release, failed, awaitingDDP
    }
    private var records: [String] = []
    private var devices: [UUID:Int] = [:]
    mutating func add(_ event: Event, _ id: UUID? = nil, value: Int = 0) {
        var n = 0
        if let id {
            if devices[id] == nil { devices[id] = devices.count + 1 }
            n = devices[id] ?? 0
        }
        if records.count >= 512 { records.removeFirst(64) }
        records.append("\(Int(Date().timeIntervalSince1970)) #\(n) \(event.rawValue) \(value)")
    }
    var report: String {
        "WGlow \(AppRelease.version ?? "dev")\nunix-time device event value\n" + records.joined(separator: "\n") + "\n"
    }
}

/// The socket is notification-only. Re-read /json/si for authority so a stale
/// notification can't cancel a new manual command or a new lease.
final class WLEDNotifications {
    private var listener: Task<Void,Never>?
    init(_ config: WLEDServerConfig, signal: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard var parts = URLComponents(string: "ws://\(config.host):\(config.httpPort)") else { return }
        parts.path = "/ws"
        guard let url = parts.url else { return }
        listener = Task.detached(priority: .utility) {
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            var delay: UInt64 = 3
            while !Task.isCancelled {
                let socket = session.webSocketTask(with: url)
                socket.maximumMessageSize = 262144
                socket.resume()
                do {
                    while !Task.isCancelled {
                        let message = try await withTaskCancellationHandler {
                            try await socket.receive()
                        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
                        guard case .string(let text) = message, text.contains("\"state\"") else { continue }
                        delay = 3
                        await signal(true)
                        try await Task.sleep(nanoseconds: 120_000_000)
                    }
                } catch {
                    if !Task.isCancelled { await signal(false) }
                }
                socket.cancel(with: .goingAway, reason: nil)
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(60, delay * 2)
            }
        }
    }
    deinit {
        listener?.cancel()
    }
}

final class NetworkChanges {
    private let monitor = NWPathMonitor()
    init(changed: @escaping @MainActor @Sendable () -> Void) {
        monitor.pathUpdateHandler = { _ in Task { @MainActor in changed() } }
        monitor.start(queue: DispatchQueue(label: "WGlow.routes"))
    }
    deinit { monitor.cancel() }
}
