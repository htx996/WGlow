import Foundation

/// Experimental HDR-to-SDR adapter: full-range ARGB2101010, Display P3 + ST 2084 PQ.
/// Decode with a 1024-entry PQ table, convert linear P3 to linear sRGB, compress luminance
/// and gamut, then encode SDR.
/// The floating LED path never reads the 8-bit border detection buffer for color.
public enum HDRToneMapper {
    private static let pqNits: [Double] = (0...1023).map { code in
        let m1 = 2610.0 / 16384.0
        let m2 = 2523.0 / 32.0
        let c1 = 3424.0 / 4096.0
        let c2 = 2413.0 / 128.0
        let c3 = 2392.0 / 128.0
        let p = pow(Double(code) / 1023.0, 1 / m2)
        return 10000 * pow(max(p - c1, 0) / max(c2 - c3 * p, 1e-10), 1 / m1)
    }

    private static let srgb: [Float] = (0...4095).map { i in
        let x = Double(i) / 4095.0
        let v = x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        return Float(v)
    }

    public static func luminanceNits(pqCode: Int) -> Double { pqNits[max(0, min(1023, pqCode))] }

    /// Map 203-nit reference white to 0.75 linear SDR, with a continuous shoulder above white.
    /// The shoulder stays monotonic and converges to 1 without clipping all highlights.
    public static func compressLuminance(_ nits: Double) -> Double {
        guard nits.isFinite, nits > 0 else { return 0 }
        let normalized = nits / 203.0
        if normalized <= 1 { return normalized * 0.75 }
        let excess = normalized - 1
        return 0.75 + 0.25 * excess / (excess + 1.0 / 3.0)
    }

    @inline(__always)
    private static func encode(_ value: Double) -> Float {
        let u = max(0, min(1, value)) * 4095
        let i = min(4094, Int(u))
        return srgb[i] + (srgb[i+1] - srgb[i]) * Float(u - Double(i))
    }

    /// Return SDR RGB bytes; the top two alpha bits are not color data.
    public static func mapPacked(_ word: UInt32) -> (UInt8, UInt8, UInt8) {
        let v = mapFloat(word, exposure: 1)
        return (byte(v.x), byte(v.y), byte(v.z))
    }

    private static func byte(_ x: Float) -> UInt8 { UInt8(clamping: Int((x*255).rounded())) }

    static func mapFloat(_ word: UInt32, exposure: Double, sdrBlend: Double = 0) -> SIMD3<Float> {
        let pr = pqNits[Int((word >> 20) & 1023)]
        let pg = pqNits[Int((word >> 10) & 1023)]
        let pb = pqNits[Int(word & 1023)]
        // D65 Display P3 -> linear sRGB (same white point).
        let r = 1.224940 * pr - 0.224940 * pg
        let g = -0.042057 * pr + 1.042057 * pg
        let b = -0.019638 * pr - 0.078636 * pg + 1.098274 * pb
        let y = max(0, 0.2126 * r + 0.7152 * g + 0.0722 * b)
        guard y > 0 else { return .zero }
        let compressed = compressLuminance(y * exposure)
        let mapped = compressed + sdrBlend * (min(1, y / 203) - compressed)
        let scale = mapped / y
        let rs = r * scale, gs = g * scale, bs = b * scale
        // Compress chroma towards the neutral of equal luminance, preserving the tone curve.
        let lo = min(rs, min(gs, bs)), hi = max(rs, max(gs, bs))
        var chroma = 1.0
        if lo < 0 { chroma = min(chroma, mapped / (mapped - lo)) }
        if hi > 1 { chroma = min(chroma, (1 - mapped) / (hi - mapped)) }
        return SIMD3(encode(mapped + (rs - mapped) * chroma),
                encode(mapped + (gs - mapped) * chroma),
                encode(mapped + (bs - mapped) * chroma))
    }

    /// Reuse an exact 10-bit RGB match within this frame. Ignore only the two alpha bits.
    /// Exposure and the automatic SDR/HDR transition are constant for the mapper's lifetime.
    struct PixelMapper {
        let exposure: Double
        let sdrBlend: Double
        private var previous: UInt32 = .max
        private var color: SIMD3<Float> = .zero

        init(exposure: Double, sdrBlend: Double) {
            self.exposure = exposure
            self.sdrBlend = sdrBlend
        }

        @inline(__always)
        mutating func map(_ word: UInt32) -> SIMD3<Float> {
            let rgb = word & 0x3fff_ffff
            if rgb != previous {
                previous = rgb
                color = HDRToneMapper.mapFloat(rgb, exposure: exposure, sdrBlend: sdrBlend)
            }
            return color
        }
    }

    /// Source must be a locked l10r pixel buffer with at least stride*height bytes.
    public static func convertToBGRA(baseAddress: UnsafeRawPointer, width: Int, height: Int,
                                     bytesPerRow: Int, into output: inout [UInt8]) -> Bool {
        var unused = [SIMD3<Float>]()
        return convert(baseAddress: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow,
                       exposure: 1, keepFloat: false, into: &output, rgb: &unused)
    }

    static func convert(baseAddress: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
                        exposure: Double, keepFloat: Bool, sdrBlend: Double = 0, into output: inout [UInt8], rgb: inout [SIMD3<Float>]) -> Bool {
        guard (1...640).contains(width), (1...360).contains(height), bytesPerRow >= width * 4 else { return false }
        if keepFloat && rgb.count != width*height { rgb = Array(repeating: .zero, count: width*height) }
        let count = width * height * 4
        if output.count != count { output = [UInt8](repeating: 0, count: count) }
        var mapper = PixelMapper(exposure: exposure, sdrBlend: sdrBlend)
        for y in 0..<height {
            for x in 0..<width {
                let word = UInt32(littleEndian: baseAddress.loadUnaligned(fromByteOffset: y * bytesPerRow + x * 4, as: UInt32.self))
                let v = mapper.map(word)
                if keepFloat { rgb[y*width+x] = v }
                let i = (y * width + x) * 4
                output[i] = byte(v.z); output[i + 1] = byte(v.y); output[i + 2] = byte(v.x); output[i + 3] = 255
            }
        }
        return true
    }
}

/// Estimate the 98th percentile of visible highlights on a sparse grid.
/// Ignore letterbox black and hold gain through fades. Compress fast, lift slowly.
struct HDRAdaptation {
    private(set) var highRange = false
    private(set) var sdrBlend = 1.0
    private var switchingSince: TimeInterval?
    private var gain = 1.0
    private var last: TimeInterval?
    private var bins = [Int](repeating: 0, count: 128)

    mutating func measure(_ base: UnsafeRawPointer, width: Int, height: Int, stride: Int, now: TimeInterval) -> Double {
        bins.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        var samples = 0
        for y in Swift.stride(from: 0, to: height, by: max(1,height/32)) {
            for x in Swift.stride(from: 0, to: width, by: max(1,width/48)) {
                let pixel = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: y*stride + x*4, as: UInt32.self))
                let code = Int(max(pixel & 1023, (pixel >> 10) & 1023, (pixel >> 20) & 1023))
                if code > 64 { bins[code >> 3] += 1; samples += 1 }
            }
        }
        defer { last = now }
        guard samples > 0 else { return gain }
        var rank = samples / 50
        for i in bins.indices.reversed() {
            rank -= bins[i]
            if rank < 0 {
                let peak = HDRToneMapper.luminanceNits(pqCode: i*8 + 4)
                // A brief specular flash should not change the transfer curve.
                let dtBlend = min(0.25, max(0, now - (last ?? now)))
                if last == nil {
                    highRange = peak > 260
                    sdrBlend = highRange ? 0 : 1
                } else if highRange ? peak < 215 : peak > 260 {
                    if switchingSince == nil { switchingSince = now }
                    if now - (switchingSince ?? now) >= (highRange ? 1.0 : 0.12) {
                        highRange.toggle()
                        switchingSince = nil
                    }
                } else { switchingSince = nil }
                sdrBlend += ((highRange ? 0.0 : 1.0) - sdrBlend) * (1 - exp(-dtBlend / 0.16))
                let target = min(1.35, max(0.55, pow(400/max(1,peak), 0.22)))
                let dt = min(0.25, max(0, now - (last ?? now)))
                let alpha = last == nil ? 1 : 1 - exp(-dt / (target < gain ? 0.18 : 0.85))
                gain += (target - gain) * alpha
                break
            }
        }
        return gain
    }
}
