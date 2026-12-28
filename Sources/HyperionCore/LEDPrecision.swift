import Foundation

/// Red varies fastest in .cube files. Keep only the validated, portable text
/// in exported configurations and decode once when importing a profile.
public struct CubeLUT: Codable, Equatable, Sendable {
    public let name: String
    public let size: Int
    private let source: Data
    private let entries: [SIMD3<Float>]
    private let lower: SIMD3<Float>
    private let scale: SIMD3<Float>

    public enum Failure: LocalizedError {
        case invalid
        public var errorDescription: String? { "需要完整的 2–65 阶三维 .cube 文件，大小限 16 MB。" }
    }

    public init(name: String, data: Data) throws {
        guard data.count <= 16_777_216, let text = String(data: data, encoding: .utf8) else { throw Failure.invalid }
        var n = 0, values = [SIMD3<Float>]()
        var low = SIMD3<Float>.zero, high = SIMD3<Float>(repeating: 1)
        for line in text.split(whereSeparator: \.isNewline) {
            let tokens = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard let first = tokens.first, first != "TITLE" else { continue }
            if first == "LUT_3D_SIZE" {
                guard n == 0, tokens.count == 2, let dimension = Int(tokens[1]),
                      (2...65).contains(dimension) else { throw Failure.invalid }
                n = dimension
                values.reserveCapacity(n*n*n)
                continue
            }
            let domain = first == "DOMAIN_MIN" || first == "DOMAIN_MAX"
            let fields = tokens.dropFirst(domain ? 1 : 0)
            guard fields.count == 3 else { throw Failure.invalid }
            let numbers = fields.compactMap { Float($0) }
            guard numbers.count == 3, numbers.allSatisfy({ $0.isFinite && abs($0) <= 65504 }) else { throw Failure.invalid }
            let v = SIMD3<Float>(numbers[0], numbers[1], numbers[2])
            if first == "DOMAIN_MIN" { low = v }
            else if first == "DOMAIN_MAX" { high = v }
            else {
                guard values.count < n*n*n else { throw Failure.invalid }
                values.append(v)
            }
        }
        guard n >= 2, values.count == n*n*n, (0..<3).allSatisfy({ high[$0] - low[$0] >= 1e-7 }) else { throw Failure.invalid }
        self.name = String(name.prefix(128))
        source = data
        entries = values
        size = n
        lower = low
        scale = Float(n-1) / (high - low)
    }

    private enum CodingKeys: String, CodingKey { case name, source }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(name: c.decode(String.self, forKey: .name), data: c.decode(Data.self, forKey: .source))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name && lhs.source == rhs.source }

    func apply(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let u = ((rgb - lower) * scale).clamped(lowerBound: .zero, upperBound: .init(repeating: Float(size - 1)))
        let x = min(size - 2, Int(u.x)), y = min(size - 2, Int(u.y)), z = min(size - 2, Int(u.z))
        let base = x + size * (y + size*z)
        let f = u - SIMD3(Float(x), Float(y), Float(z))
        func row(_ index: Int) -> SIMD3<Float> {
            entries[index] + (entries[index+1] - entries[index]) * f.x
        }
        func plane(_ start: Int) -> SIMD3<Float> {
            let a = row(start)
            return a + (row(start + size) - a) * f.y
        }
        let a = plane(base)
        return (a + (plane(base + size*size) - a) * f.z).clamped(lowerBound: .zero, upperBound: .one)
    }
}

/// Per-output, capture-queue only. Compare every packed pixel, including the
/// last row of a region. Never use a hash, a time threshold or a sampled probe
/// to decide that a light can reuse its previous uncalibrated mean.
private struct PQRegionCache {
    struct Key: Equatable {
        let width, height, depthX, depthY: Int
        let exposure, blend: Double
        let mode: ColorSamplingMode
    }

    private var previous: Key?
    private var pixels = [UInt8]()
    private var means = [SIMD3<Float>]()
    private var offset = 0
    private var ready = false
    private var matches = 0
    private var bypass = 0

    mutating func begin(_ key: Key?, count: Int) -> Bool {
        // Avoid copying moving video when exposure is changing or no regions
        // matched. Bypassing the cache always runs the full original sampler.
        if bypass > 0 {
            bypass -= 1
            return false
        }
        guard let key, key == previous else {
            previous = key
            ready = false
            return false
        }
        let bytes = 8 * (key.width * key.depthY + key.height * key.depthX)
        if pixels.count != bytes { pixels = .init(repeating: 0, count: bytes) }
        if means.count != count { means = .init(repeating: .zero, count: count) }
        offset = 0
        matches = 0
        return true
    }

    mutating func lookup(_ index: Int, source: UnsafeRawPointer, stride: Int,
                         rowBytes: Int, rows: Int) -> SIMD3<Float>? {
        let start = offset
        offset += rowBytes * rows
        precondition(offset <= pixels.count)
        let valid = ready
        let hit = pixels.withUnsafeMutableBytes { storage -> Bool in
            let saved = storage.baseAddress! + start
            var row = 0
            if valid {
                while row < rows && memcmp(saved + row * rowBytes, source + row * stride, rowBytes) == 0 {
                    row += 1
                }
                if row == rows { return true }
            }
            while row < rows {
                memcpy(saved + row * rowBytes, source + row * stride, rowBytes)
                row += 1
            }
            return false
        }
        if hit { matches += 1 }
        return hit ? means[index] : nil
    }

    mutating func store(_ mean: SIMD3<Float>, at index: Int) { means[index] = mean }
    mutating func finish() {
        if ready && matches == 0 {
            // Retry after six fully sampled frames of motion. No frames are dropped.
            bypass = 6
            ready = false
        } else {
            ready = true
        }
    }
}

struct LEDPrecisionSampler {
    private var cache = PQRegionCache()
    private var previous: WLEDLayoutConfig?
    private var positions: [WLEDDDPProtocol.LEDPosition] = []
    private var active: [Int] = []
    private static let linear = (0..<256).map { decode(Float($0) / 255) }
    static func decode(_ v: Float) -> Float {
        v <= 0.04045 ? v/12.92 : pow((v + 0.055)/1.055, 2.4)
    }
    static func encode(_ v: Float) -> Float {
        v <= 0.0031308 ? v*12.92 : 1.055 * pow(v, 1/2.4) - 0.055
    }

    static func calibrate(_ mean: SIMD3<Float>, _ c: ColorCalibrationConfig) -> SIMD3<Float> {
        var v = c.cube?.apply(mean) ?? mean
        let y = v.x * 0.2126 + v.y * 0.7152 + v.z * 0.0722
        v = (y + (v - y) * Float(c.saturation)).clamped(lowerBound: .zero, upperBound: .one)
        func correct(_ x: Float, _ gamma: Double, _ gain: Double) -> Float {
            x * 255 <= Float(c.blackThreshold) ? 0 : min(1, pow(x, Float(gamma)) * Float(gain * c.brightness))
        }
        return SIMD3(correct(v.x, c.gammaRed, c.gainRed), correct(v.y, c.gammaGreen, c.gainGreen),
                     correct(v.z, c.gammaBlue, c.gainBlue)) * 255
    }

    mutating func sample(base: UnsafeRawPointer, width: Int, height: Int, stride: Int,
                         hdr: [SIMD3<Float>]?, pqExposure: Double? = nil, sdrBlend: Double = 0,
                         border: DetectedBorder, layout: WLEDLayoutConfig,
                         calibration c: ColorCalibrationConfig, whiteMix: Double?, whiteGain: Double = 1,
                         region: SegmentRegion? = nil, into out: inout [Double]) {
        guard width > 0, height > 0, stride >= width*4, hdr == nil || hdr?.count == width*height else {
            out.removeAll()
            return
        }
        if previous != layout {
            cache = PQRegionCache()
            positions = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
            active = WLEDDDPProtocol.activePhysicalIndices(layout: layout)
            previous = layout
        }
        let clipped = border.left >= 0 && border.right >= 0 && border.top >= 0 && border.bottom >= 0
            && width - border.left - border.right >= max(8,width/4)
            && height - border.top - border.bottom >= max(8,height/4)
        let ox = clipped ? border.left : 0, oy = clipped ? border.top : 0
        let w = width - ox - (clipped ? border.right : 0), h = height - oy - (clipped ? border.bottom : 0)
        let dh = region == .ambient ? h : max(1, min(h, Int((Double(h)*layout.hDepthRatio).rounded())))
        let dw = max(1, min(w, Int((Double(w)*layout.vDepthRatio).rounded())))
        let channels = whiteMix == nil ? 3 : 4
        let count = layout.outputLEDCount * channels
        if out.count != count { out = Array(repeating: 0, count: count) }
        else { out.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
        let mode = c.samplingMode ?? .mean
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var mapper = HDRToneMapper.PixelMapper(exposure: pqExposure ?? 1, sdrBlend: sdrBlend)
        let regions = min(active.count, positions.count)
        // At most one strip per edge. Oversubscribed edges may repeat pixels;
        // use the uncached path for them and for independently routed segments.
        let eligible = region == nil && pqExposure != nil && w <= 640 && h <= 360
            && max(layout.topCount, layout.bottomCount) <= w
            && max(layout.leftCount, layout.rightCount) <= h
        let reuse = cache.begin(eligible ? .init(width: w, height: h, depthX: dw, depthY: dh,
            exposure: pqExposure ?? 1, blend: sdrBlend, mode: mode) : nil, count: regions)
        for i in 0..<regions {
            let p = positions[i], idx = p.indexInEdge, n = p.edgeCount
            let horizontal = p.edge == .top || p.edge == .bottom
            let x = horizontal ? idx*w/n : (p.edge == .left ? 0 : w-dw)
            let y = horizontal ? (p.edge == .top ? 0 : h-dh) : idx*h/n
            let ex = horizontal ? max(x+1, (idx+1)*w/n) : x+dw
            let ey = horizontal ? y+dh : max(y+1, (idx+1)*h/n)
            var mean: SIMD3<Float>
            if reuse, let cached = cache.lookup(i, source: base + (oy+y)*stride + (ox+x)*4,
                                                 stride: stride, rowBytes: (ex-x)*4, rows: ey-y) {
                mean = cached
            } else {
                var sum = SIMD3<Float>.zero
                for row in y..<ey {
                    let start = (oy+row)*stride + ox*4
                    for col in x..<ex {
                        let k = start + col*4
                        var v: SIMD3<Float>
                        if pqExposure != nil {
                            let word = UInt32(littleEndian: base.loadUnaligned(fromByteOffset: k, as: UInt32.self))
                            v = mapper.map(word)
                            if mode == .linearLight { v = SIMD3(Self.decode(v.x),Self.decode(v.y),Self.decode(v.z)) }
                        } else if let hdr {
                            v = hdr[(oy+row)*width + ox+col]
                            if mode == .linearLight { v = SIMD3(Self.decode(v.x),Self.decode(v.y),Self.decode(v.z)) }
                        } else if mode == .linearLight {
                            v = SIMD3(Self.linear[Int(bytes[k+2])],Self.linear[Int(bytes[k+1])],Self.linear[Int(bytes[k])])
                        } else {
                            v = SIMD3(Float(bytes[k+2]),Float(bytes[k+1]),Float(bytes[k])) / 255
                        }
                        sum += mode == .meanSquared ? v*v : v
                    }
                }
                mean = sum / Float((ey-y)*(ex-x))
                if mode == .meanSquared { mean = mean.squareRoot() }
                if mode == .linearLight { mean = SIMD3(Self.encode(mean.x),Self.encode(mean.y),Self.encode(mean.z)) }
                if reuse { cache.store(mean, at: i) }
            }
            let rgb = Self.calibrate(mean, c)
            let j = active[i]*channels
            let white = Double(min(rgb.x, rgb.y, rgb.z)) * (whiteMix ?? 0)
            out[j] = Double(rgb.x) - white
            out[j+1] = Double(rgb.y) - white
            out[j+2] = Double(rgb.z) - white
            if channels == 4 { out[j+3] = min(255, white * whiteGain) }
        }
        if reuse { cache.finish() }
    }
}

struct SegmentSampler {
    private var samplers = [LEDPrecisionSampler]()
    private var scratch = [Double]()

    mutating func sample(_ route: WLEDOutputRoute, base: UnsafeRawPointer, width: Int, height: Int,
                         stride: Int, hdr: [SIMD3<Float>]?, exposure: Double?, sdrBlend: Double = 0, border: DetectedBorder,
                         layout: WLEDLayoutConfig, calibration: ColorCalibrationConfig, into output: inout [Double]) {
        if samplers.count != route.spans.count {
            samplers = Array(repeating: LEDPrecisionSampler(), count: route.spans.count)
        }
        output.removeAll(keepingCapacity: true)
        let channels = route.channels
        for (index, span) in route.spans.enumerated() {
            let profile = span.profile
            var color = calibration
            color.brightness *= profile.brightness
            color.gammaRed *= profile.gamma
            color.gammaGreen *= profile.gamma
            color.gammaBlue *= profile.gamma
            color.gainRed *= profile.red
            color.gainGreen *= profile.green
            color.gainBlue *= profile.blue
            if profile.region == .solid {
                color.cube = nil
                let rgb = LEDPrecisionSampler.calibrate(.one, color)
                let w = Double(min(rgb.x,rgb.y,rgb.z)) * (route.whiteMix ?? 0)
                scratch = [Double(rgb.x)-w,Double(rgb.y)-w,Double(rgb.z)-w]
                if channels == 4 { scratch.append(min(255,w*route.whiteGain)) }
            } else {
                let local = span.layout(layout)
                guard profile.region != .perimeter || local.outputLEDCount == span.count else {
                    output.removeAll(); return
                }
                samplers[index].sample(base: base, width: width, height: height, stride: stride,
                    hdr: hdr, pqExposure: exposure, sdrBlend: sdrBlend, border: border, layout: local, calibration: color,
                    whiteMix: route.whiteMix, whiteGain: route.whiteGain, region: profile.region, into: &scratch)
            }
            guard scratch.count == channels || scratch.count == span.count * channels else {
                output.removeAll(); return
            }
            for led in 0..<span.count {
                let pos = scratch.count == channels ? 0 : (profile.reverse ? span.count-1-led : led)*channels
                for c in 0..<channels { output.append(scratch[pos+c]) }
            }
        }
    }
}
