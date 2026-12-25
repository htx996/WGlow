import Foundation

/// 预计算的 256 项 RGB 校色查找表（LUT）。
/// 将 Gamma、白平衡增益、亮度与暗部阈值合并到一次数组查表中，运行时零 `pow()` 开销。
public struct ColorLUT: Sendable {
    public let rTable: [UInt8]
    public let gTable: [UInt8]
    public let bTable: [UInt8]
    public let saturation: Double
    public let applySaturation: Bool

    public init(calibration: ColorCalibrationConfig) {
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

    public init() {}

    public func reset() {
        current.removeAll(keepingCapacity: true)
        target.removeAll(keepingCapacity: true)
        lastUpdateTime = nil
    }

    public func setTarget(_ rgbBytes: [UInt8]) {
        if target.count != rgbBytes.count {
            target = rgbBytes.map(Double.init)
            current = target
            return
        }
        for i in 0..<rgbBytes.count {
            target[i] = Double(rgbBytes[i])
        }
    }

    /// 推进一个时间步长，返回当前平滑后的 RGB 字节数组；若尚未设置目标则返回 nil。
    public func step(now: TimeInterval, config: SmoothingConfig) -> [UInt8]? {
        guard !target.isEmpty else { return nil }
        if current.count != target.count {
            current = target
        }

        let dt: Double
        if let prev = lastUpdateTime {
            dt = max(0.0, min(0.5, now - prev))
        } else {
            dt = 0.0
        }
        lastUpdateTime = now

        let minVal = Double(config.minOutputValue)
        var output = [UInt8](repeating: 0, count: target.count)

        if !config.enabled || config.timeMs <= 1.0 || dt == 0.0 {
            for i in 0..<target.count {
                current[i] = target[i]
                let v = target[i] < minVal ? 0.0 : target[i]
                output[i] = UInt8(max(0, min(255, v.rounded())))
            }
            return output
        }

        // 时间常数 tau = timeMs / 1000.0；alpha = 1 - exp(-dt / tau)
        let tau = max(0.01, config.timeMs / 1000.0)
        let alpha = 1.0 - exp(-dt / tau)

        for i in 0..<target.count {
            let next = current[i] + (target[i] - current[i]) * alpha
            current[i] = next
            let v = next < minVal ? 0.0 : next
            output[i] = UInt8(max(0, min(255, v.rounded())))
        }
        return output
    }
}
