import Foundation
import Accelerate

/// 预计算的 256 项 RGB 校色查找表（LUT）。
/// 将 Gamma、白平衡增益、亮度与暗部阈值合并到一次数组查表中，运行时零 `pow()` 开销。
public struct ColorLUT: Sendable {
    public let rTable: [UInt8]
    public let gTable: [UInt8]
    public let bTable: [UInt8]
    public let saturation: Double
    public let applySaturation: Bool
    public let samplingMode: ColorSamplingMode
    public let sampleTable: [Int]

    // sRGB EOTF; 16-bit linear values reduce quantization prior to averaging.
    private static let linearTable = (0..<256).map { value -> Int in
        let s = Double(value) / 255.0
        let linear = s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        return Int((linear * 65535).rounded())
    }
    private static let identityTable = Array(0..<256)
    private static let squaredTable = (0..<256).map { $0 * $0 }

    /// 将区域累积值重新编码为 SDR RGB，再做原有校色。
    public func finishSample(sum: Int, count: Int) -> UInt8 {
        guard count > 0 else { return 0 }
        let mean = Double(sum) / Double(count)
        let value: Double
        switch samplingMode {
        case .mean: value = mean
        case .meanSquared: value = sqrt(mean)
        case .linearLight:
            let l = mean / 65535.0
            value = (l <= 0.0031308 ? 12.92 * l : 1.055 * pow(l, 1 / 2.4) - 0.055) * 255
        }
        return UInt8(max(0, min(255, value.rounded())))
    }

    public init(calibration: ColorCalibrationConfig) {
        self.samplingMode = calibration.samplingMode ?? .mean
        switch self.samplingMode {
        case .mean: self.sampleTable = Self.identityTable
        case .meanSquared: self.sampleTable = Self.squaredTable
        case .linearLight: self.sampleTable = Self.linearTable
        }
        let brightness = max(0.0, min(1.0, calibration.brightness))
        let threshold = Int(calibration.blackThreshold)
        self.saturation = max(0.0, min(2.5, calibration.saturation))
        self.applySaturation = abs(self.saturation - 1.0) > 0.005

        func makeTable(gamma: Double, gain: Double) -> [UInt8] {
            let g = max(0.5, min(4.0, gamma))
            let k = max(0.0, min(2.0, gain))
            return (0..<256).map { i in
                if i <= threshold { return 0 }
                let norm = Double(i) / 255.0
                let corrected = pow(norm, g) * k * brightness * 255.0
                return UInt8(max(0, min(255, corrected.rounded())))
            }
        }

        self.rTable = makeTable(gamma: calibration.gammaRed, gain: calibration.gainRed)
        self.gTable = makeTable(gamma: calibration.gammaGreen, gain: calibration.gainGreen)
        self.bTable = makeTable(gamma: calibration.gammaBlue, gain: calibration.gainBlue)
    }

    @inline(__always)
    public func transform(r: UInt8, g: UInt8, b: UInt8) -> (UInt8, UInt8, UInt8) {
        var outR = Double(r)
        var outG = Double(g)
        var outB = Double(b)

        if applySaturation {
            // Rec.709 亮度系数
            let luma = 0.2126 * outR + 0.7152 * outG + 0.0722 * outB
            outR = max(0, min(255, luma + (outR - luma) * saturation))
            outG = max(0, min(255, luma + (outG - luma) * saturation))
            outB = max(0, min(255, luma + (outB - luma) * saturation))
        }

        return (
            rTable[Int(outR.rounded())],
            gTable[Int(outG.rounded())],
            bTable[Int(outB.rounded())]
        )
    }
}

/// 时间无关的平滑引擎（对应 Hyperion.ng 的 Smoothing 思路）。
/// 根据两次输出之间的真实时间差 `dt` 做指数逼近，即使抓屏只有 20 FPS，
/// 在 45–60 Hz 输出定时器下也能保持丝滑无阶梯的灯带过渡。
public final class SmoothingEngine: @unchecked Sendable {
    private var current: [Double] = []
    private var target: [Double] = []
    private var lastUpdateTime: TimeInterval?
    private var converged = false
    private var previousConfig: SmoothingConfig?
    private var linearStart: [Double] = []
    private var linearElapsed: TimeInterval = 0
    private var legacyOutputScratch: [UInt8] = []

    public init() {}

    public func reset() {
        current.removeAll(keepingCapacity: true)
        target.removeAll(keepingCapacity: true)
        legacyOutputScratch.removeAll(keepingCapacity: true)
        lastUpdateTime = nil
        previousConfig = nil
        linearStart.removeAll(keepingCapacity: true)
        linearElapsed = 0
        converged = false
    }

    /// 首次可发送的屏幕帧直接作为平滑基准，不从断线前或尚未输出的暗色帧渐变。
    @discardableResult
    func prime(_ rgbBytes: [UInt8], now: TimeInterval, config: SmoothingConfig, into out: inout [UInt8]) -> Bool {
        reset()
        setTarget(rgbBytes)
        return step(now: now, config: config, into: &out).hasData
    }

    func setFloatingTarget(_ values: [Double]) {
        guard target != values else { return }
        if current.count != values.count { current = values }
        linearStart = current
        target = values
        linearElapsed = 0
        converged = false
    }

    public func setTarget(_ rgbBytes: [UInt8]) {
        if target.count != rgbBytes.count {
            target = rgbBytes.map(Double.init)
            current = target
            linearStart = current
            linearElapsed = 0
            converged = false
            return
        }
        var changed = false
        for i in 0..<rgbBytes.count {
            let v = Double(rgbBytes[i])
            if target[i] != v {
                target[i] = v
                changed = true
            }
        }
        if changed {
            linearStart = current
            linearElapsed = 0
            converged = false
        }
    }

    /// 零分配推进一个时间步长：写入复用的 `out` 缓冲，并返回 `(hasData, didChange)`。
    /// 若已完全收敛到目标值则 `didChange == false`，便于上层跳过重复 UDP 发包。
    @discardableResult
    public func step(now: TimeInterval, config: SmoothingConfig, into out: inout [UInt8]) -> (hasData: Bool, didChange: Bool) {
        guard !target.isEmpty else { return (false, false) }
        if current.count != target.count {
            current = target
            converged = false
        }

        let dt: Double
        if let prev = lastUpdateTime {
            dt = max(0.0, min(0.5, now - prev))
        } else {
            dt = 0.0
        }
        lastUpdateTime = now

        if previousConfig != config {
            if previousConfig?.mode != config.mode || previousConfig?.timeMs != config.timeMs {
                linearStart = current
                linearElapsed = 0
            }
            previousConfig = config
            converged = false
        }
        if converged && out.count == target.count {
            return (true, false)
        }

        if out.count != target.count {
            out = [UInt8](repeating: 0, count: target.count)
        }

        let minVal = Double(config.minOutputValue)
        var didChange = false

        if !config.enabled || config.timeMs <= 1.0 || dt == 0.0 {
            for i in 0..<target.count {
                current[i] = target[i]
                let v = target[i] < minVal ? 0.0 : target[i]
                let byte = UInt8(max(0, min(255, v.rounded())))
                if out[i] != byte {
                    out[i] = byte
                    didChange = true
                }
            }
            converged = true
            return (true, didChange)
        }

        // 时间常数 tau = timeMs / 1000.0；alpha = 1 - exp(-dt / tau)
        var tau = max(0.01, config.timeMs / 1000.0)
        if config.adaptive == true {
            // RMS channel change separates broad cuts from a single
            // flickering pixel. vDSP works directly on contiguous Double buffers.
            var delta = 0.0
            vDSP_distancesqD(current, 1, target, 1, &delta, vDSP_Length(target.count))
            let rms = sqrt(delta / Double(target.count))
            if rms >= 55 { tau = min(tau, 0.025) }
            else if rms < 6 { tau = min(0.65, tau * 1.6) }
        }
        let alpha = 1.0 - exp(-dt / tau)
        let isLinear = config.mode == .linear
        if linearStart.count != target.count { linearStart = current }
        if isLinear { linearElapsed += dt }
        let progress = min(1.0, linearElapsed / tau)
        var maxRemaining = 0.0

        for i in 0..<target.count {
            let dark = config.adaptive == true && target[i] < 14 && current[i] < 14
            let next = isLinear
                ? linearStart[i] + (target[i] - linearStart[i]) * progress
                : current[i] + (target[i] - current[i]) * (dark ? alpha * 0.6 : alpha)
            let diff = abs(target[i] - next)
            if dark && target[i] > 0 && abs(target[i] - current[i]) < 0.7 {
                // Hysteresis for low-level sensor/PQ noise. True black always settles.
                continue
            }
            if diff < 0.25 {
                current[i] = target[i]
            } else {
                current[i] = next
                if diff > maxRemaining { maxRemaining = diff }
            }
            let v = current[i] < minVal ? 0.0 : current[i]
            let byte = UInt8(max(0, min(255, v.rounded())))
            if out[i] != byte {
                out[i] = byte
                didChange = true
            }
        }
        converged = (maxRemaining == 0.0)
        return (true, didChange)
    }

    /// 推进一个时间步长，返回当前平滑后的 RGB 字节数组；若尚未设置目标则返回 nil。
    public func step(now: TimeInterval, config: SmoothingConfig) -> [UInt8]? {
        let (hasData, _) = step(now: now, config: config, into: &legacyOutputScratch)
        return hasData ? legacyOutputScratch : nil
    }
}

