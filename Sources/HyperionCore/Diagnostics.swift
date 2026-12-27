import Foundation
import Combine

public struct OutputMetrics: Equatable, Sendable {
    public var captureFPS: Double = 0
    public var sentFPS: Double = 0
    public var droppedFrames: Int = 0
    public var resolution = "—"
    public var detectedBorder: DetectedBorder = .zero
}

/// A single reading per distinct captured frame. Smoothing ticks and keepalives
/// can reuse the same frame. This buffer exists only during an explicit test.
final class LatencyProbe {
    let start: UInt64
    let deadline: UInt64
    private var lastStamp: UInt64 = 0
    private(set) var samples = [Double]()

    init(start: UInt64, deadline: UInt64) {
        self.start = start
        self.deadline = deadline
    }

    func record(stamp: UInt64, now: UInt64) {
        guard stamp >= start, stamp > lastStamp, now >= stamp, now <= deadline else { return }
        lastStamp = stamp
        samples.append(Double(now - stamp) / 1_000_000)
    }
}

public struct LatencySummary: Equatable, Sendable {
    public let median: Double
    public let p95: Double
    public let count: Int

    init?(_ samples: [Double]) {
        guard !samples.isEmpty else { return nil }
        let values = samples.sorted()
        count = values.count
        median = (values[(count - 1) / 2] + values[count / 2]) / 2
        p95 = values[(count * 95 - 1) / 100]
    }
}

/// Snapshot on the capture and network queues. Never access a published
/// controller property on those queues to decide whether statistics are needed.
struct FrameTotals: Sendable {
    var captured = 0
    var sent = 0
    var dropped = 0
    var resolution = "—"
    var border = DetectedBorder.zero

    func metrics(since baseline: Self, seconds: Double) -> OutputMetrics {
        var result = OutputMetrics()
        if seconds > 0 {
            result.captureFPS = Double(max(0, captured - baseline.captured)) / seconds
            result.sentFPS = Double(max(0, sent - baseline.sent)) / seconds
        }
        result.droppedFrames = dropped
        result.resolution = resolution
        result.detectedBorder = border
        return result
    }
}

struct FrameSnapshot {
    let time: UInt64
    var totals: [UUID: FrameTotals]

    func elapsed(since earlier: Self) -> Double {
        guard time > earlier.time else { return 0 }
        return Double(time - earlier.time) / 1_000_000_000
    }
}

final class FrameCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var collecting = false
    private var values = [UUID: FrameTotals]()

    func reset(collecting: Bool, clearDrops: Bool = false) {
        lock.withLock {
            self.collecting = collecting
            if clearDrops { values.removeAll() }
            else { values = values.mapValues { FrameTotals(dropped: $0.dropped) } }
        }
    }

    func capture(_ ids: [UUID], border: DetectedBorder, resolution: @autoclosure () -> String) {
        lock.withLock {
            guard collecting else { return }
            let size = resolution()
            for id in ids {
                values[id, default: FrameTotals()].captured += 1
                values[id]?.resolution = size
                values[id]?.border = border
            }
        }
    }

    func sent(_ id: UUID) {
        lock.withLock {
            guard collecting else { return }
            values[id, default: FrameTotals()].sent += 1
        }
    }

    func dropped(_ id: UUID) {
        lock.withLock { values[id, default: FrameTotals()].dropped += 1 }
    }

    func snapshot() -> [UUID: FrameTotals] { lock.withLock { values } }
}

public struct PerformanceResult: Equatable, Sendable {
    public let elapsed: Double
    public let captureFPS: Double
    public let sentFPS: Double
    public let drops: Int
    public let dropPercent: Double?
    public let latency: LatencySummary?

    init(from before: FrameTotals, to after: FrameTotals, seconds: Double, latency: LatencySummary?) {
        elapsed = seconds
        let metrics = after.metrics(since: before, seconds: seconds)
        captureFPS = metrics.captureFPS
        sentFPS = metrics.sentFPS
        drops = max(0, after.dropped - before.dropped)
        let attempted = max(0, after.sent - before.sent) + drops
        dropPercent = attempted > 0 ? 100 * Double(drops) / Double(attempted) : nil
        self.latency = latency
    }

    var report: String {
        var line = String(format: "seconds=%.2f capture_fps=%.2f send_fps=%.2f drops=%d", elapsed, captureFPS, sentFPS, drops)
        if let dropPercent { line += String(format: " drop_pct=%.2f", dropPercent) }
        if let latency {
            line += String(format: " samples=%d median_ms=%.3f p95ms=%.3f", latency.count, latency.median, latency.p95)
        } else { line += " samples=0" }
        return line
    }
}

/// Only the diagnostic window observes snapshots and the test countdown.
@MainActor
public final class DiagnosticsModel: ObservableObject {
    public static let testDuration = 10
    @Published public private(set) var outputs: [UUID: OutputMetrics] = [:]
    @Published public internal(set) var results: [UUID: PerformanceResult] = [:]
    @Published public internal(set) var remaining = 0
    public var isTesting: Bool { remaining > 0 }
    var visibilityChanged: ((Bool) -> Void)?

    public var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            visibilityChanged?(isVisible)
            if !isVisible { reset() }
        }
    }

    func publish(_ values: [UUID: OutputMetrics]) {
        if isVisible && values != outputs { outputs = values }
    }

    func reset() {
        if !outputs.isEmpty { outputs.removeAll() }
        if !results.isEmpty { results.removeAll() }
        if remaining != 0 { remaining = 0 }
    }
}
