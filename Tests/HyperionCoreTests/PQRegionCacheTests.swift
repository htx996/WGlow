import Testing
@testable import HyperionCore

@Suite("Packed HDR sampling matches a fresh sampler on every frame")
struct PQRegionCacheTests {
    @Test(arguments: ColorSamplingMode.allCases)
    func exactReuse(mode: ColorSamplingMode) {
        let width = 96, height = 54, stride = 103
        var pixels: [UInt32] = (0..<(height * stride)).map { i in
            let red = UInt32(200 + i % 410)
            let green = UInt32(310 + i % 330)
            let blue = UInt32(270 + i % 200)
            return (red << 20) | (green << 10) | blue
        }
        var layout = WLEDLayoutConfig(topCount: 35, rightCount: 18, bottomCount: 28, leftCount: 19,
            startOffset: 81, blacklistStart: 100, blacklistCount: 20)
        var c = ColorCalibrationConfig(samplingMode: mode)
        var sampler = LEDPrecisionSampler()
        var output = [Double]()
        var exposure = 0.87, blend = 0.17
        var border = DetectedBorder.zero
        var mix: Double?
        func check() {
            var reference = LEDPrecisionSampler()
            var exact = [Double]()
            pixels.withUnsafeBytes { raw in
                func sample(_ sampler: inout LEDPrecisionSampler, into values: inout [Double]) {
                    sampler.sample(base: raw.baseAddress!, width: width, height: height, stride: stride*4,
                        hdr: nil, pqExposure: exposure, sdrBlend: blend, border: border,
                        layout: layout, calibration: c, whiteMix: mix, into: &values)
                }
                sample(&sampler, into: &output)
                sample(&reference, into: &exact)
            }
            #expect(output.elementsEqual(exact, by: { $0.bitPattern == $1.bitPattern }))
        }
        for _ in 0..<4 { check() }
        for index in [0, width-1, (height-1)*stride, (height-1)*stride+width-1,
                      stride*3+width/2, stride*(height/2)+width-1] {
            let original = output
            pixels[index] ^= 0x1ff00000
            check()
            #expect(original != output)
            pixels[index] ^= 0x1ff00000
            check()
            #expect(original == output)
        }
        c.brightness = 0.77
        c.saturation = 1.35
        mix = 0.42
        check()
        exposure = 0.96
        check()
        blend = 0.63
        for _ in 0..<4 { check() }
        c.samplingMode = mode == .mean ? .linearLight : .mean
        for _ in 0..<4 { check() }
        border = .init(top: 6, bottom: 6, left: 3, right: 3)
        for _ in 0..<4 { check() }
        border = .init(top: 7, bottom: 5, left: 4, right: 2)
        check()
        layout.startOffset = 2
        layout.clockwise.toggle()
        for _ in 0..<4 { check() }
        for frame in 0..<14 {
            if frame < 5 { for i in pixels.indices { pixels[i] ^= 0x10100403 } }
            check()
        }
        layout.topCount = 109
        for _ in 0..<3 { check() }
    }
}
