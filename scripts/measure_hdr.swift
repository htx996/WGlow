import Darwin
// CPU microseconds per frame for one WLED output. No screen capture or network access.
// Compile with -DOLD against 2018cfe to measure the 0.1.25 full-frame automatic path.
// See PERFORMANCE.md for the comparison commands.
import Foundation

private func cpuMicroseconds() -> Double {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * 1e6
        + Double(ru.ru_utime.tv_usec + ru.ru_stime.tv_usec)
}
@main struct Probe {
    static func main() {
        let width = 320
        let height = 180
        let row = width * 4
        let layout = WLEDLayoutConfig(
            topCount: 35, rightCount: 18, bottomCount: 28, leftCount: 19, startOffset: 81, blacklistStart: 100,
            blacklistCount: 20)
        let c = ColorCalibrationConfig()
        var cfg = CaptureConfig()
        cfg.blackBorder.enabled = true
        var target = [Double]()
        for pattern in ["blocks", "detail", "bars", "static", "partial", "motion"] {
            var data = [[UInt32]]()
            for frame in 0..<12 {
                var p = [UInt32]()
                for y in 0..<height {
                    for x in 0..<width {
                        var u: UInt32 = 0
                        let code = pattern == "blocks" ? x / 20 + y / 12 : x * 13 + y * 29
                        let unchanged = pattern == "static" || (pattern == "partial" && (x >= 30 || y >= 24))
                        let tick = unchanged ? 0 : frame
                        let r = 210 + (code * 13 + tick * 11) % 500
                        let g = 260 + (code * 17 + tick * 15) % 380
                        let b = 270 + (code * 3 + tick * 20) % 220
                        if pattern != "bars" || (y >= 22 && y < height - 22) {
                            u = UInt32(r << 20) | UInt32(g << 10) | UInt32(b)
                        }
                        p.append(u)
                    }
                }
                data.append(p)
            }
            for automatic in [false, true] {
                let proc = ImageProcessor()
                var sampler = LEDPrecisionSampler()
                var digest: UInt64 = 0
                #if OLD
                    var hdr = [SIMD3<Float>]()
                    var bgra = [UInt8]()
                #endif
                // Mix each floating-point channel into the digest in physical LED order.
                func run(_ n: Int) {
                    for j in 0..<n {
                        let steady = pattern == "static" || pattern == "partial" || pattern == "motion"
                        let gain = steady ? 0.91 : 0.88 + Double(j % 8) * 0.01
                        let blend = automatic ? (steady ? 0.34 : Double(j % 11) / 10) : 0
                        data[j % data.count].withUnsafeBytes { buf in
                            let ptr = buf.baseAddress!
                            #if OLD
                                if automatic {
                                    precondition(
                                        HDRToneMapper.convert(
                                            baseAddress: ptr, width: width, height: height, bytesPerRow: row,
                                            exposure: gain, keepFloat: true, sdrBlend: blend, into: &bgra,
                                            rgb: &hdr))
                                    bgra.withUnsafeBytes { mapped in
                                        let a = mapped.baseAddress!
                                        let border = proc.detectActiveBorder(
                                            baseAddress: a, width: width, height: height, bytesPerRow: row,
                                            config: cfg)
                                        sampler.sample(
                                            base: a, width: width, height: height, stride: row, hdr: hdr,
                                            border: border, layout: layout, calibration: c, whiteMix: nil,
                                            into: &target)
                                    }
                                } else {
                                    let border = proc.detectActiveBorder(
                                        baseAddress: ptr, width: width, height: height, bytesPerRow: row,
                                        config: cfg, pqExposure: gain)
                                    sampler.sample(
                                        base: ptr, width: width, height: height, stride: row, hdr: nil,
                                        pqExposure: gain, border: border, layout: layout, calibration: c,
                                        whiteMix: nil, into: &target)
                                }
                            #else
                                let border = proc.detectActiveBorder(
                                    baseAddress: ptr, width: width, height: height, bytesPerRow: row, config: cfg,
                                    pqExposure: gain, sdrBlend: blend)
                                sampler.sample(
                                    base: ptr, width: width, height: height, stride: row, hdr: nil,
                                    pqExposure: gain, sdrBlend: blend, border: border, layout: layout,
                                    calibration: c, whiteMix: nil, into: &target)
                            #endif
                        }
                        for v in target { digest = digest &* 31 &+ v.bitPattern }
                    }
                }
                run(12)
                let start = cpuMicroseconds()
                run(180)
                let time = (cpuMicroseconds() - start) / 180
                print(pattern, automatic ? "auto" : "hdr", time, digest)
            }
        }
    }
}
