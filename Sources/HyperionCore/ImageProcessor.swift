import Foundation
import CoreVideo
import Accelerate

public struct DetectedBorder: Equatable, Sendable {
    public var top: Int
    public var bottom: Int
    public var left: Int
    public var right: Int
    /// 整帧过暗无法可靠判定黑边（对齐 Hyperion.ng unknown 状态），防抖器应保持上一帧稳定结果。
    public var isUnknown: Bool

    public init(top: Int = 0, bottom: Int = 0, left: Int = 0, right: Int = 0, isUnknown: Bool = false) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
        self.isUnknown = isUnknown
    }

    public static let zero = DetectedBorder()
    public static let unknown = DetectedBorder(isUnknown: true)

    public var isZero: Bool {
        !isUnknown && top == 0 && bottom == 0 && left == 0 && right == 0
    }

    public func isApproximatelyEqual(to other: DetectedBorder, tolerance: Int = 1) -> Bool {
        guard !isUnknown, !other.isUnknown else { return isUnknown == other.isUnknown }
        return abs(top - other.top) <= tolerance
            && abs(bottom - other.bottom) <= tolerance
            && abs(left - other.left) <= tolerance
            && abs(right - other.right) <= tolerance
    }

    public var description: String {
        if isUnknown { return "未知(暗场保持)" }
        return isZero ? "无黑边" : "上\(top) 下\(bottom) 左\(left) 右\(right)"
    }
}

public struct ProcessedFrame: Sendable {
    public let rgbData: Data
    public let width: Int
    public let height: Int
    public let detectedBorder: DetectedBorder
}

/// 对齐 Hyperion.ng 的多帧防抖、±1px 滞回与暗场 unknown 保持黑边处理器。
public final class BlackBorderProcessor: @unchecked Sendable {
    private var activeBorder: DetectedBorder = .zero
    private var candidateBorder: DetectedBorder = .zero
    private var hasInitialMeasurement = false
    private var initialZeroCount = 0
    private var consistentCount: Int = 0
    private var inconsistentCount: Int = 0
    private var unknownCount: Int = 0

    public init() {}

    public func reset() {
        activeBorder = .zero
        candidateBorder = .zero
        hasInitialMeasurement = false
        initialZeroCount = 0
        consistentCount = 0
        inconsistentCount = 0
        unknownCount = 0
    }

    public func update(measured: DetectedBorder, config: BlackBorderConfig) -> DetectedBorder {
        guard config.enabled else {
            reset()
            return .zero
        }

        if measured.isUnknown {
            unknownCount += 1
            if !hasInitialMeasurement { initialZeroCount = 0 }
            consistentCount = 0
            inconsistentCount = 0
            candidateBorder = activeBorder
            if unknownCount >= max(1, config.unknownFrameCount) {
                activeBorder = .zero
                candidateBorder = .zero
            }
            return activeBorder
        }
        unknownCount = 0

        let neededConfirm = max(1, config.consistentFrameCount)

        // At stream startup there is no previous border to protect. A detected
        // border can be used for the first visible frame. Keep an initial zero
        // provisional until it has also been observed for the full confirmation
        // period: on wake, the first frame may precede the letterboxed video.
        if !hasInitialMeasurement {
            if measured.isZero {
                initialZeroCount += 1
                if initialZeroCount >= neededConfirm { hasInitialMeasurement = true }
                return .zero
            }
            activeBorder = measured
            candidateBorder = measured
            hasInitialMeasurement = true
            initialZeroCount = 0
            consistentCount = 0
            inconsistentCount = 0
            return activeBorder
        }

        let maxInconsistent = max(0, config.maxInconsistentCount)
        let tolerance = 1

        if measured.isApproximatelyEqual(to: activeBorder, tolerance: tolerance) {
            consistentCount = 0
            inconsistentCount = 0
            candidateBorder = activeBorder
            return activeBorder
        }

        if candidateBorder.isApproximatelyEqual(to: activeBorder, tolerance: 0) {
            candidateBorder = measured
            consistentCount = 1
            inconsistentCount = 0
        } else if measured.isApproximatelyEqual(to: candidateBorder, tolerance: tolerance) {
            consistentCount += 1
            inconsistentCount = 0
        } else {
            inconsistentCount += 1
            if inconsistentCount > maxInconsistent {
                candidateBorder = measured
                consistentCount = 1
                inconsistentCount = 0
            }
        }

        if !candidateBorder.isApproximatelyEqual(to: activeBorder, tolerance: 0), consistentCount >= neededConfirm {
            activeBorder = candidateBorder
            consistentCount = 0
            inconsistentCount = 0
        }

        return activeBorder
    }
}

/// 高性能图像预处理管线：
/// - 基于 Accelerate (`vImage`) 直接对 `CVPixelBuffer` (`32BGRA`) 做处理
/// - 输入尺寸等于目标尺寸且无裁剪时，直接跳过冗余 `vImageScale_ARGB8888`
/// - 内置带多帧防抖的 `BlackBorderProcessor`
public final class ImageProcessor: @unchecked Sendable {
    private var bgraScratch: [UInt8] = []
    var detectedHDR: Bool { hdrAdaptation.highRange }
    private var hdrAdaptation = HDRAdaptation()
    private(set) var hdrFloat: [SIMD3<Float>] = []
    private(set) var hdrBGRAScratch: [UInt8] = []
    private var rgbScratch: [UInt8] = []
    private var cropScratch: [UInt8] = []
    private let borderProcessor = BlackBorderProcessor()
    private var borderFrameCounter: Int = 0
    private var lastMeasuredBorder: DetectedBorder = .zero
    private var lastActiveBorder: DetectedBorder = .zero

    public init() {}

    public func resetBorderState() {
        borderProcessor.reset()
        borderFrameCounter = 0
        lastMeasuredBorder = .zero
        lastActiveBorder = .zero
    }

    /// 零拷贝黑边检测（直接读取 `CVPixelBuffer` `32BGRA`，不分配、不转 RGB、每 4 帧扫一次 + 隔像素抽样）。
    /// 返回当前生效的防抖黑边，供 WLED 直采模式直接作为采样裁剪边界使用。
    public func detectActiveBorder(in pixelBuffer: CVPixelBuffer, config: CaptureConfig) -> DetectedBorder {
        guard config.blackBorder.enabled else {
            if borderFrameCounter != 0 || !lastMeasuredBorder.isZero {
                resetBorderState()
            }
            return .zero
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 4, height > 4 else { return .zero }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return lastActiveBorder }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return lastActiveBorder }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        return detectActiveBorder(baseAddress: base, width: width, height: height, bytesPerRow: rowBytes, config: config)
    }

    /// 供已锁定 `CVPixelBuffer` 的调用方复用同一把 Lock（避免同一帧重复 Lock/Unlock）。
    public func detectActiveBorder(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: CaptureConfig,
        pqExposure: Double? = nil,
        sdrBlend: Double = 0
    ) -> DetectedBorder {
        guard config.blackBorder.enabled else {
            if borderFrameCounter != 0 || !lastMeasuredBorder.isZero {
                resetBorderState()
            }
            return .zero
        }
        guard width > 4, height > 4 else { return .zero }

        let scheduled = borderFrameCounter % 4 == 0
        borderFrameCounter &+= 1
        if !scheduled && !lastActiveBorder.isZero { return lastActiveBorder }

        let measured = Self.scanBorderBGRA(
            baseAddress: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow,
            config: config.blackBorder, pqExposure: pqExposure, sdrBlend: sdrBlend,
            probeOnly: !scheduled, darkHold: lastMeasuredBorder.isUnknown
        )
        if scheduled {
            lastMeasuredBorder = measured
            // 仅把真实测量算作一次证据；每四帧扫描一次，换算时间窗以接近旧配置的帧数。
            var measuredConfig = config.blackBorder
            measuredConfig.consistentFrameCount = (max(1, measuredConfig.consistentFrameCount) - 1) / 4 + 1
            measuredConfig.unknownFrameCount = (max(1, measuredConfig.unknownFrameCount) - 1) / 4 + 1
            measuredConfig.maxInconsistentCount = max(0, measuredConfig.maxInconsistentCount) / 4
            lastActiveBorder = borderProcessor.update(measured: lastMeasuredBorder, config: measuredConfig)
        }
        return Self.samplingBorder(stable: lastActiveBorder, measured: measured,
                                   width: width, height: height, config: config.blackBorder)
    }

    // A newly letterboxed scene can make entire LED rows black while the
    // 50-frame filter settles. Crop only the current frame on strong evidence.
    // Never feed this provisional crop back into the debouncer or dark hold.
    private static func samplingBorder(stable: DetectedBorder, measured: DetectedBorder,
                                       width: Int, height: Int, config: BlackBorderConfig) -> DetectedBorder {
        guard stable.isZero, !measured.isUnknown, !measured.isZero else { return stable }
        func paired(_ a: Int, _ b: Int, _ dimension: Int) -> Bool {
            min(a, b) - max(0, config.blurRemoveCnt) >= max(3, dimension / 25) && abs(a - b) <= 1
        }
        let horizontal = paired(measured.top, measured.bottom, height)
        let vertical = paired(measured.left, measured.right, width)
        return DetectedBorder(top: horizontal ? measured.top : 0, bottom: horizontal ? measured.bottom : 0,
                              left: vertical ? measured.left : 0, right: vertical ? measured.right : 0)
    }

    /// 针对 `32BGRA` 像素缓冲区的自动黑边检测（零分配，兼容暗场 unknown、字幕翼部对称与 `blurRemoveCnt` 内缩）。
    public static func detectBlackBorderBGRA(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: BlackBorderConfig,
        pqExposure: Double? = nil,
        sdrBlend: Double = 0
    ) -> DetectedBorder {
        scanBorderBGRA(baseAddress: baseAddress, width: width, height: height, bytesPerRow: bytesPerRow,
                       config: config, pqExposure: pqExposure, sdrBlend: sdrBlend, probeOnly: false, darkHold: false)
    }

    private static func scanBorderBGRA(
        baseAddress: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
        config: BlackBorderConfig, pqExposure: Double?, sdrBlend: Double, probeOnly: Bool, darkHold: Bool
    ) -> DetectedBorder {
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / 80)
        let stepY = max(1, height / 45)
        let threshold = config.threshold
        var mapper = HDRToneMapper.PixelMapper(exposure: pqExposure ?? 1, sdrBlend: sdrBlend)
        func black(_ x: Int, _ y: Int) -> Bool {
            let idx = y * bytesPerRow + x * 4
            if pqExposure != nil {
                let word = UInt32(littleEndian: baseAddress.loadUnaligned(fromByteOffset: idx, as: UInt32.self))
                let v = mapper.map(word)
                return (max(v.x, v.y, v.z) * 255).rounded() <= Float(threshold)
            }
            // BGRA 顺序：ptr[idx]=B, +1=G, +2=R
            return ptr[idx] <= threshold && ptr[idx + 1] <= threshold && ptr[idx + 2] <= threshold
        }
        // Between scheduled scans, skip full scans on a normal desktop or
        // a dark frame. Use the wings so centered subtitles don't mask bars.
        if probeOnly {
            guard width > 4, height > 4 else { return .zero }
            let x = width / 8, y = height / 8
            let horizontal = black(x, 0) && black(x, height-1)
            let vertical = black(0, y) && black(width-1, y)
            // A title or transport button can cover the outer probe itself.
            let inset = height / 11
            guard horizontal || vertical || (black(width/2, inset) && black(width/2, height-1-inset))
                else { return .zero }
            if darkHold {
                let mid = height / 2
                guard !black(width/2, mid) || !black(width/4, mid) || !black(3*width/4, mid)
                    || !black(width/2, height/4) || !black(width/2, 3*height/4) else { return .zero }
            }
        }
        return detectBlackBorderCore(width: width, height: height, stepX: stepX, stepY: stepY,
                                     config: config, isBlackPixel: black)
    }

    private static func detectBlackBorderCore(
        width: Int,
        height: Int,
        stepX: Int,
        stepY: Int,
        config: BlackBorderConfig,
        isBlackPixel: (Int, Int) -> Bool
    ) -> DetectedBorder {
        guard width > 4, height > 4 else { return .zero }
        let ratio = max(0.05, min(0.45, config.maxBorderRatio))
        let maxV = max(0, Int(Double(height) * ratio))
        let maxH = max(0, Int(Double(width) * ratio))
        let blurRemove = max(0, config.blurRemoveCnt)
        let edgeSkip = min(1, max(0, blurRemove))

        func isBlackSpan(fixed: Int, start: Int, end: Int, step: Int, horizontal: Bool,
                         allowed: Int? = nil) -> Bool {
            guard end > start else { return false }
            let samples = max(1, (end - start + step - 1) / step)
            let maxAllowed = allowed ?? (samples / 30)
            var nonBlack = 0
            var pos = start
            while pos < end {
                let black = horizontal ? isBlackPixel(pos, fixed) : isBlackPixel(fixed, pos)
                if !black {
                    nonBlack += 1
                    if nonBlack > maxAllowed { return false }
                }
                pos += step
            }
            return true
        }

        let xStart = min(edgeSkip, width - 1)
        let xEnd = max(xStart + 1, width - edgeSkip)
        let yStart = min(edgeSkip, height - 1)
        let yEnd = max(yStart + 1, height - edgeSkip)

        func isBlackRow(_ y: Int) -> Bool {
            isBlackSpan(fixed: y, start: xStart, end: xEnd, step: stepX, horizontal: true)
        }
        func isBlackCol(_ x: Int) -> Bool {
            isBlackSpan(fixed: x, start: yStart, end: yEnd, step: stepY, horizontal: false)
        }

        var top = 0
        while top < maxV && isBlackRow(top) { top += 1 }
        var bottom = 0
        while bottom < maxV && isBlackRow(height - 1 - bottom) { bottom += 1 }
        var left = 0
        while left < maxH && isBlackCol(left) { left += 1 }
        var right = 0
        while right < maxH && isBlackCol(width - 1 - right) { right += 1 }

        // 暗场/纯黑屏保护：上下或左右同时触达检测上限时视为 unknown，保持上一帧稳定黑边
        if (maxV > 0 && top >= maxV && bottom >= maxV) || (maxH > 0 && left >= maxH && right >= maxH) {
            return .unknown
        }

        let minSymV = max(3, height / 25)
        // Player chrome can break BOTH outer scans. Look for a common clean
        // gap behind the controls, then require sustained picture on both sides.
        // Never skip a solid strip of picture just because a darker row follows.
        let firstHit = min(top, bottom)
        if height >= 45, firstHit < min(maxV, height / 10) {
            let gap = max(2, (height + 20) / 40)
            let maxLine = max(1, height / 90)
            var cleanRows = 0
            var wideRows = 0
            let probeStep = max(1, width / 12)
            let halfRow = ((xEnd - xStart + probeStep - 1) / probeStep) / 2
            func wide(_ y: Int) -> Bool {
                !isBlackSpan(fixed: y, start: xStart, end: xEnd, step: probeStep,
                             horizontal: true, allowed: halfRow)
            }
            for d in firstHit..<maxV {
                let opposite = height - 1 - d
                let upperBlack = d < top || isBlackRow(d)
                let lowerBlack = d < bottom || isBlackRow(opposite)
                if upperBlack && lowerBlack {
                    wideRows = 0
                    cleanRows += 1
                    if d + 1 == maxV && cleanRows >= gap { return .unknown }
                    continue
                }
                if cleanRows >= gap && d >= minSymV && d + 1 < maxV {
                    // Allow a one-row difference from scaling, then check the next
                    // row too. An ambiguous dark shot must not confirm the toolbar.
                    if !isBlackRow(d + 1) && !isBlackRow(opposite - 1)
                        && (!upperBlack || !isBlackRow(d + 2))
                        && (!lowerBlack || !isBlackRow(opposite - 2)) {
                        top = upperBlack ? d + 1 : d
                        bottom = lowerBlack ? d + 1 : d
                        break
                    }
                    if d >= height / 9 { return .unknown }
                }
                cleanRows = 0
                if d >= height / 9 { break }
                // Sparse titles and button clusters are fine. A wide line is
                // allowed only at seek-bar thickness, scaled to capture size.
                if (!upperBlack && wide(d)) || (!lowerBlack && wide(opposite)) {
                    wideRows += 1
                    if wideRows > maxLine { break }
                } else {
                    wideRows = 0
                }
            }
        }

        // 字幕/角标容错：当对称边已清晰识别出电影黑边时，若对边仅中间被字幕挡住但两侧翼部仍为纯黑，则自动对称补齐
        let wingW = max(2, Int((Double(width) * 0.16).rounded()))
        func hasBlackRowWings(_ y: Int) -> Bool {
            let lEnd = min(width, xStart + wingW)
            let rStart = max(0, xEnd - wingW)
            return isBlackSpan(fixed: y, start: xStart, end: lEnd, step: stepX, horizontal: true)
                && isBlackSpan(fixed: y, start: rStart, end: xEnd, step: stepX, horizontal: true)
        }
        if top >= minSymV && top < maxV && bottom < top {
            var allWingsBlack = true
            let yFrom = max(0, height - top)
            let yTo = max(yFrom, height - 1 - bottom)
            if yFrom <= yTo {
                for y in yFrom...yTo where !hasBlackRowWings(y) {
                    allWingsBlack = false
                    break
                }
            }
            if allWingsBlack { bottom = top }
        } else if bottom >= minSymV && bottom < maxV && top < bottom {
            var allWingsBlack = true
            let yFrom = max(0, top)
            let yTo = min(height - 1, bottom - 1)
            if yFrom <= yTo {
                for y in yFrom...yTo where !hasBlackRowWings(y) {
                    allWingsBlack = false
                    break
                }
            }
            if allWingsBlack { top = bottom }
        }

        let minSymH = max(3, width / 25)
        let wingH = max(2, Int((Double(height) * 0.16).rounded()))
        func hasBlackColWings(_ x: Int) -> Bool {
            let tEnd = min(height, yStart + wingH)
            let bStart = max(0, yEnd - wingH)
            return isBlackSpan(fixed: x, start: yStart, end: tEnd, step: stepY, horizontal: false)
                && isBlackSpan(fixed: x, start: bStart, end: yEnd, step: stepY, horizontal: false)
        }
        if left >= minSymH && left < maxH && right < left {
            var allWingsBlack = true
            let xFrom = max(0, width - left)
            let xTo = max(xFrom, width - 1 - right)
            if xFrom <= xTo {
                for x in xFrom...xTo where !hasBlackColWings(x) {
                    allWingsBlack = false
                    break
                }
            }
            if allWingsBlack { right = left }
        } else if right >= minSymH && right < maxH && left < right {
            var allWingsBlack = true
            let xFrom = max(0, left)
            let xTo = min(width - 1, right - 1)
            if xFrom <= xTo {
                for x in xFrom...xTo where !hasBlackColWings(x) {
                    allWingsBlack = false
                    break
                }
            }
            if allWingsBlack { left = right }
        }

        // 对齐 Hyperion.ng blurRemoveCnt：检测到黑边后向画面内多退若干像素，消除抗锯齿灰边
        if blurRemove > 0 {
            if top > 0 { top = min(maxV, top + blurRemove) }
            if bottom > 0 { bottom = min(maxV, bottom + blurRemove) }
            if left > 0 { left = min(maxH, left + blurRemove) }
            if right > 0 { right = min(maxH, right + blurRemove) }
        }

        return DetectedBorder(top: top, bottom: bottom, left: left, right: right)
    }

    func pqExposure(base: UnsafeRawPointer, width: Int, height: Int, stride: Int, adaptive: Bool) -> Double {
        adaptive ? hdrAdaptation.measure(base, width: width, height: height, stride: stride,
                                         now: ProcessInfo.processInfo.systemUptime) : 1
    }

    func pqMapping(base: UnsafeRawPointer, width: Int, height: Int, stride: Int,
                   adaptive: Bool, automatic: Bool) -> (exposure: Double, blend: Double) {
        let exposure = pqExposure(base: base, width: width, height: height, stride: stride, adaptive: adaptive || automatic)
        return (exposure, automatic ? hdrAdaptation.sdrBlend : 0)
    }

    func prepareHDR(base: UnsafeRawPointer, width: Int, height: Int, stride: Int, adaptive: Bool, automatic: Bool = false, keepFloat: Bool) -> Bool {
        guard (1...640).contains(width), (1...360).contains(height), stride >= width*4 else { return false }
        let mapping = pqMapping(base: base, width: width, height: height, stride: stride, adaptive: adaptive, automatic: automatic)
        return HDRToneMapper.convert(baseAddress: base, width: width, height: height, bytesPerRow: stride,
                                     exposure: mapping.exposure, keepFloat: keepFloat, sdrBlend: mapping.blend, into: &hdrBGRAScratch, rgb: &hdrFloat)
    }

    public func process(pixelBuffer: CVPixelBuffer, config: CaptureConfig) -> ProcessedFrame? {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let dstW = max(16, min(640, config.targetWidth))
        let dstH = max(9, min(360, config.targetHeight))

        if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_ARGB2101010LEPacked {
            guard prepareHDR(base: baseAddress, width: srcWidth, height: srcHeight, stride: bytesPerRow,
                             adaptive: config.adaptiveHDR == true, automatic: config.dynamicRange == .automatic, keepFloat: false) else { return nil }
            // Read a local immutable snapshot, allowing processBGRA to mutate its other scratch buffers.
            let mapped = hdrBGRAScratch
            return mapped.withUnsafeBytes { raw in
                guard let address = raw.baseAddress else { return nil }
                return processBGRA(baseAddress: address, srcWidth: srcWidth, srcHeight: srcHeight,
                    srcBytesPerRow: srcWidth * 4, dstWidth: dstW, dstHeight: dstH, blackBorder: config.blackBorder)
            }
        }
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        return processBGRA(
            baseAddress: baseAddress,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            srcBytesPerRow: bytesPerRow,
            dstWidth: dstW,
            dstHeight: dstH,
            blackBorder: config.blackBorder
        )
    }

    /// 独立的 BGRA 内存块处理方法（方便单元测试）。
    public func processBGRA(
        baseAddress: UnsafeRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        srcBytesPerRow: Int,
        dstWidth: Int,
        dstHeight: Int,
        blackBorder: BlackBorderConfig = BlackBorderConfig(enabled: false)
    ) -> ProcessedFrame? {
        guard srcWidth > 0, srcHeight > 0, dstWidth > 0, dstHeight > 0 else { return nil }

        let rgbRowBytes = dstWidth * 3
        let rgbCount = rgbRowBytes * dstHeight
        if rgbScratch.count != rgbCount {
            rgbScratch = [UInt8](repeating: 0, count: rgbCount)
        }

        let convErr: vImage_Error
        if srcWidth == dstWidth && srcHeight == dstHeight {
            // 同尺寸：直接跳过 vImageScale_ARGB8888，省去一次全帧拷贝与缩放
            convErr = rgbScratch.withUnsafeMutableBytes { dstRaw in
                var sBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: baseAddress),
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcBytesPerRow
                )
                var dBuf = vImage_Buffer(
                    data: dstRaw.baseAddress!,
                    height: vImagePixelCount(dstHeight),
                    width: vImagePixelCount(dstWidth),
                    rowBytes: rgbRowBytes
                )
                return vImageConvert_BGRA8888toRGB888(&sBuf, &dBuf, vImage_Flags(kvImageNoFlags))
            }
        } else {
            let bgraRowBytes = dstWidth * 4
            let bgraCount = bgraRowBytes * dstHeight
            if bgraScratch.count != bgraCount {
                bgraScratch = [UInt8](repeating: 0, count: bgraCount)
            }

            let scaleErr = bgraScratch.withUnsafeMutableBytes { dstRaw -> vImage_Error in
                var srcBuffer = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: baseAddress),
                    height: vImagePixelCount(srcHeight),
                    width: vImagePixelCount(srcWidth),
                    rowBytes: srcBytesPerRow
                )
                var dstBuffer = vImage_Buffer(
                    data: dstRaw.baseAddress!,
                    height: vImagePixelCount(dstHeight),
                    width: vImagePixelCount(dstWidth),
                    rowBytes: bgraRowBytes
                )
                return vImageScale_ARGB8888(&srcBuffer, &dstBuffer, nil, vImage_Flags(kvImageNoFlags))
            }
            guard scaleErr == kvImageNoError else { return nil }

            convErr = bgraScratch.withUnsafeBytes { srcRaw in
                rgbScratch.withUnsafeMutableBytes { dstRaw in
                    var sBuf = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcRaw.baseAddress!),
                        height: vImagePixelCount(dstHeight),
                        width: vImagePixelCount(dstWidth),
                        rowBytes: bgraRowBytes
                    )
                    var dBuf = vImage_Buffer(
                        data: dstRaw.baseAddress!,
                        height: vImagePixelCount(dstHeight),
                        width: vImagePixelCount(dstWidth),
                        rowBytes: rgbRowBytes
                    )
                    return vImageConvert_BGRA8888toRGB888(&sBuf, &dBuf, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        guard convErr == kvImageNoError else { return nil }

        var activeBorder = DetectedBorder.zero
        if blackBorder.enabled {
            let measured = Self.detectBlackBorder(
                rgb: rgbScratch,
                width: dstWidth,
                height: dstHeight,
                config: blackBorder
            )
            let stable = borderProcessor.update(measured: measured, config: blackBorder)
            activeBorder = Self.samplingBorder(stable: stable, measured: measured,
                                               width: dstWidth, height: dstHeight, config: blackBorder)

            if !activeBorder.isZero {
                let innerW = dstWidth - activeBorder.left - activeBorder.right
                let innerH = dstHeight - activeBorder.top - activeBorder.bottom
                if innerW >= max(8, dstWidth / 4), innerH >= max(8, dstHeight / 4) {
                    let rowLen = innerW * 3
                    let totalBytes = rowLen * innerH
                    if cropScratch.count != totalBytes {
                        cropScratch = [UInt8](repeating: 0, count: totalBytes)
                    }
                    cropScratch.withUnsafeMutableBytes { dstRaw in
                        rgbScratch.withUnsafeBytes { srcRaw in
                            guard let dstBase = dstRaw.baseAddress, let srcBase = srcRaw.baseAddress else { return }
                            for y in 0..<innerH {
                                let srcOff = ((y + activeBorder.top) * dstWidth + activeBorder.left) * 3
                                memcpy(dstBase.advanced(by: y * rowLen), srcBase.advanced(by: srcOff), rowLen)
                            }
                        }
                    }
                    return ProcessedFrame(
                        rgbData: Data(cropScratch),
                        width: innerW,
                        height: innerH,
                        detectedBorder: activeBorder
                    )
                }
            }
        }

        return ProcessedFrame(
            rgbData: Data(rgbScratch),
            width: dstWidth,
            height: dstHeight,
            detectedBorder: activeBorder
        )
    }

    public static func detectBlackBorder(
        rgb: [UInt8],
        width: Int,
        height: Int,
        config: BlackBorderConfig
    ) -> DetectedBorder {
        guard width > 4, height > 4, rgb.count >= width * height * 3 else { return .zero }
        let threshold = config.threshold
        return rgb.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return .zero }
            return detectBlackBorderCore(
                width: width,
                height: height,
                stepX: 1,
                stepY: 1,
                config: config
            ) { x, y in
                let idx = (y * width + x) * 3
                return ptr[idx] <= threshold && ptr[idx + 1] <= threshold && ptr[idx + 2] <= threshold
            }
        }
    }
}

