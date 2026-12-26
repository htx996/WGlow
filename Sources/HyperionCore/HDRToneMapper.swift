import Foundation

/// Experimental HDR-to-SDR adapter: full-range ARGB2101010, Display P3 + ST 2084 PQ.
/// Decode with a 1024-entry PQ table, convert linear P3 to linear sRGB, compress luminance
/// and gamut, encode SDR. The legacy LED samplers consume the resulting 8-bit sRGB image.
/// This is a fixed, original tone curve, not HyperHDR's adaptive/3D LUT pipeline.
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

    private static let srgb: [UInt8] = (0...4095).map { i in
        let x = Double(i) / 4095.0
        let v = x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        return UInt8(max(0, min(255, (v * 255).rounded())))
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
    private static func encode(_ value: Double) -> UInt8 {
        srgb[Int((max(0, min(1, value)) * 4095).rounded())]
    }

    /// Return SDR RGB bytes; the top two alpha bits are not color data.
    public static func mapPacked(_ word: UInt32) -> (UInt8, UInt8, UInt8) {
        let pr = pqNits[Int((word >> 20) & 1023)]
        let pg = pqNits[Int((word >> 10) & 1023)]
        let pb = pqNits[Int(word & 1023)]
        // D65 Display P3 -> linear sRGB (same white point).
        let r = 1.224940 * pr - 0.224940 * pg
        let g = -0.042057 * pr + 1.042057 * pg
        let b = -0.019638 * pr - 0.078636 * pg + 1.098274 * pb
        let y = max(0, 0.2126 * r + 0.7152 * g + 0.0722 * b)
        guard y > 0 else { return (0, 0, 0) }
        let mapped = compressLuminance(y)
        let scale = mapped / y
        let rs = r * scale, gs = g * scale, bs = b * scale
        // Compress chroma towards the neutral of equal luminance, preserving the tone curve.
        let lo = min(rs, min(gs, bs)), hi = max(rs, max(gs, bs))
        var chroma = 1.0
        if lo < 0 { chroma = min(chroma, mapped / (mapped - lo)) }
        if hi > 1 { chroma = min(chroma, (1 - mapped) / (hi - mapped)) }
        return (encode(mapped + (rs - mapped) * chroma),
                encode(mapped + (gs - mapped) * chroma),
                encode(mapped + (bs - mapped) * chroma))
    }

    /// Source must be a locked l10r pixel buffer with at least stride*height bytes.
    public static func convertToBGRA(baseAddress: UnsafeRawPointer, width: Int, height: Int,
                                     bytesPerRow: Int, into output: inout [UInt8]) -> Bool {
        guard (1...640).contains(width), (1...360).contains(height), bytesPerRow >= width * 4 else { return false }
        let count = width * height * 4
        if output.count != count { output = [UInt8](repeating: 0, count: count) }
        for y in 0..<height {
            for x in 0..<width {
                let word = UInt32(littleEndian: baseAddress.loadUnaligned(fromByteOffset: y * bytesPerRow + x * 4, as: UInt32.self))
                let (r, g, b) = mapPacked(word)
                let i = (y * width + x) * 4
                output[i] = b; output[i + 1] = g; output[i + 2] = r; output[i + 3] = 255
            }
        }
        return true
    }
}
