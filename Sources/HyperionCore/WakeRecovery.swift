import Foundation

/// Use monotonic time. Only the initial read probes use shorter timeouts.
/// The regular retry path remains responsible for ownership, writes and DDP confirmation.
struct WakeRecovery {
    let startedAt: TimeInterval

    func fastRead(at now: TimeInterval) -> Bool { now - startedAt < 12 }
    func deferDiscovery(at now: TimeInterval) -> Bool { now - startedAt < 8 }

    func retryDelay(at now: TimeInterval, normal: TimeInterval) -> TimeInterval {
        let elapsed = now - startedAt
        if elapsed < 8 { return 1 }
        if elapsed < 20 { return min(normal, 2) }
        if elapsed < 45 { return min(normal, 3) }
        return normal
    }
}

/// Sparse samples of the same cropped surface. Keep neither a pixel buffer nor
/// a full image. A cursor or minor rounding differences must not restart capture.
struct FrameSample {
    let hdr: Bool
    let pixels: SIMD16<UInt32>

    init(hdr: Bool, pixels: SIMD16<UInt32>) {
        self.hdr = hdr
        self.pixels = pixels
    }

    init(base: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int, hdr: Bool) {
        var values = SIMD16<UInt32>()
        for i in 0..<16 {
            let x = (2 * (i % 4) + 1) * width / 8
            let y = (2 * (i / 4) + 1) * height / 8
            values[i] = base.loadUnaligned(fromByteOffset: y * rowBytes + x * 4, as: UInt32.self)
        }
        self.init(hdr: hdr, pixels: values)
    }

    func differs(from other: Self) -> Bool {
        guard hdr == other.hdr else { return false }
        let bits = hdr ? 10 : 8
        let mask = (1 << bits) - 1
        var changed = 0
        for i in 0..<16 {
            for channel in 0..<3 {
                let shift = channel * bits
                let a = Int(pixels[i] >> shift) & mask
                let b = Int(other.pixels[i] >> shift) & mask
                if abs(a - b) > mask / 16 {
                    changed += 1
                    break
                }
            }
        }
        return changed >= 3
    }
}

/// Shared by one serial capture queue and the controller's existing 1 Hz timer.
final class CaptureWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProgress: UInt64
    private var latest: FrameSample?
    private var nextProbe: UInt64 = 0

    init(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lastProgress = now
    }

    func received(_ sample: FrameSample?, at now: UInt64) {
        lock.withLock {
            // .idle is normal for a static screen, but cannot replace a first frame.
            guard sample != nil || latest != nil else { return }
            if let sample { latest = sample }
            lastProgress = now
            nextProbe = 0
        }
    }

    func beginProbe(at now: UInt64) -> UInt64? {
        lock.withLock {
            guard now >= nextProbe, now >= lastProgress + 6_000_000_000 else { return nil }
            nextProbe = now + 30_000_000_000
            return lastProgress
        }
    }

    func stalled(since stamp: UInt64, comparedWith probe: FrameSample?) -> Bool {
        lock.withLock {
            guard let probe, lastProgress == stamp else { return false }
            return latest?.differs(from: probe) ?? true
        }
    }
}
