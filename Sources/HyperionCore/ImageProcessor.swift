import Foundation
import CoreVideo
import Accelerate

public struct DetectedBorder: Equatable, Sendable {
    public var top: Int
    public var bottom: Int
    public var left: Int
    public var right: Int

    public init(top: Int = 0, bottom: Int = 0, left: Int = 0, right: Int = 0) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public static let zero = DetectedBorder()

    public var isZero: Bool {
        top == 0 && bottom == 0 && left == 0 && right == 0
    }

    public var description: String {
        isZero ? "无黑边" : "上\(top) 下\(bottom) 左\(left) 右\(right)"
    }
}

public struct ProcessedFrame: Sendable {
    public let rgbData: Data
    public let width: Int
    public let height: Int
    public let detectedBorder: DetectedBorder
}

/// 带多帧防抖与滞回（Hysteresis）的黑边处理器，避免暗场/切镜时黑边频繁闪烁。
public final class BlackBorderProcessor: @unchecked Sendable {
    private var activeBorder: DetectedBorder = .zero
    private var candidateBorder: DetectedBorder = .zero
    private var consistentCount: Int = 0
    private var inconsistentCount: Int = 0

    public init() {}

    public func reset() {
        activeBorder = .zero
        candidateBorder = .zero
        consistentCount = 0
        inconsistentCount = 0
    }

    public func update(measured: DetectedBorder, config: BlackBorderConfig) -> DetectedBorder {
        guard config.enabled else {
            reset()
            return .zero
        }

        let neededConfirm = max(1, config.consistentFrameCount)
        let maxInconsistent = max(0, config.maxInconsistentCount)

        if measured == activeBorder {
            consistentCount = 0
            inconsistentCount = 0
            candidateBorder = activeBorder
            return activeBorder
        }

        if candidateBorder == activeBorder {
            // 开始跟踪新的候选黑边
            candidateBorder = measured
            consistentCount = 1
            inconsistentCount = 0
        } else if measured == candidateBorder {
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

        if candidateBorder != activeBorder && consistentCount >= neededConfirm {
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
    private var rgbScratch: [UInt8] = []
    private var cropScratch: [UInt8] = []
    private let borderProcessor = BlackBorderProcessor()
    private var borderFrameCounter: Int = 0
    private var lastMeasuredBorder: DetectedBorder = .zero

    public init() {}

    public func resetBorderState() {
        borderProcessor.reset()
        borderFrameCounter = 0
        lastMeasuredBorder = .zero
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

        let shouldScan = (borderFrameCounter % 4 == 0)
        if !shouldScan {
            borderFrameCounter = (borderFrameCounter &+ 1)
            return borderProcessor.update(measured: lastMeasuredBorder, config: config.blackBorder)
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            borderFrameCounter = (borderFrameCounter &+ 1)
            return borderProcessor.update(measured: lastMeasuredBorder, config: config.blackBorder)
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        return detectActiveBorder(baseAddress: base, width: width, height: height, bytesPerRow: rowBytes, config: config)
    }

    /// 供已锁定 `CVPixelBuffer` 的调用方复用同一把 Lock（避免同一帧重复 Lock/Unlock）。
    public func detectActiveBorder(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: CaptureConfig
    ) -> DetectedBorder {
        guard config.blackBorder.enabled else {
            if borderFrameCounter != 0 || !lastMeasuredBorder.isZero {
                resetBorderState()
            }
            return .zero
        }
        guard width > 4, height > 4 else { return .zero }

        let shouldScan = (borderFrameCounter % 4 == 0)
        borderFrameCounter = (borderFrameCounter &+ 1)

        if shouldScan {
            lastMeasuredBorder = Self.detectBlackBorderBGRA(
                baseAddress: baseAddress,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                config: config.blackBorder
            )
        }
        return borderProcessor.update(measured: lastMeasuredBorder, config: config.blackBorder)
    }

    /// 针对 `32BGRA` 像素缓冲区的隔像素黑边扫描（零分配，CPU 极低）。
    public static func detectBlackBorderBGRA(
        baseAddress: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: BlackBorderConfig
    ) -> DetectedBorder {
        guard width > 4, height > 4 else { return .zero }
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        let threshold = config.threshold
        let maxV = max(0, Int(Double(height) * max(0.05, min(0.45, config.maxBorderRatio))))
        let maxH = max(0, Int(Double(width) * max(0.05, min(0.45, config.maxBorderRatio))))
        let ignore = max(0, config.blurRemoveCnt)
        let stepX = max(1, width / 80)
        let stepY = max(1, height / 45)

        @inline(__always)
        func isBlackPixel(x: Int, y: Int) -> Bool {
            let idx = y * bytesPerRow + x * 4
            // BGRA 顺序：ptr[idx]=B, +1=G, +2=R
            return ptr[idx] <= threshold && ptr[idx + 1] <= threshold && ptr[idx + 2] <= threshold
        }

        func isBlackRow(_ y: Int) -> Bool {
            let xStart = min(ignore, width - 1)
            let xEnd = max(xStart + 1, width - ignore)
            let samples = max(1, (xEnd - xStart + stepX - 1) / stepX)
            let maxAllowed = max(0, samples / 30)
            var nonBlack = 0
            var x = xStart
            while x < xEnd {
                if !isBlackPixel(x: x, y: y) {
                    nonBlack += 1
                    if nonBlack > maxAllowed { return false }
                }
                x += stepX
            }
            return true
        }

        func isBlackCol(_ x: Int) -> Bool {
            let yStart = min(ignore, height - 1)
            let yEnd = max(yStart + 1, height - ignore)
            let samples = max(1, (yEnd - yStart + stepY - 1) / stepY)
            let maxAllowed = max(0, samples / 30)
            var nonBlack = 0
            var y = yStart
            while y < yEnd {
                if !isBlackPixel(x: x, y: y) {
                    nonBlack += 1
                    if nonBlack > maxAllowed { return false }
                }
                y += stepY
            }
            return true
        }

        var top = 0
        while top < maxV && isBlackRow(top) { top += 1 }
        var bottom = 0
        while bottom < maxV && isBlackRow(height - 1 - bottom) { bottom += 1 }
        var left = 0
        while left < maxH && isBlackCol(left) { left += 1 }
        var right = 0
        while right < maxH && isBlackCol(width - 1 - right) { right += 1 }

        if top + bottom >= Int(Double(height) * 0.8) {
            top = 0; bottom = 0
        }
        if left + right >= Int(Double(width) * 0.8) {
            left = 0; right = 0
        }

        return DetectedBorder(top: top, bottom: bottom, left: left, right: right)
    }

    public func process(pixelBuffer: CVPixelBuffer, config: CaptureConfig) -> ProcessedFrame? {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let dstW = max(16, min(640, config.targetWidth))
        let dstH = max(9, min(360, config.targetHeight))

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
            activeBorder = borderProcessor.update(measured: measured, config: blackBorder)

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
        let maxV = max(0, Int(Double(height) * max(0.05, min(0.45, config.maxBorderRatio))))
        let maxH = max(0, Int(Double(width) * max(0.05, min(0.45, config.maxBorderRatio))))
        let ignore = max(0, config.blurRemoveCnt)

        func isBlackPixel(x: Int, y: Int) -> Bool {
            let idx = (y * width + x) * 3
            return rgb[idx] <= threshold && rgb[idx + 1] <= threshold && rgb[idx + 2] <= threshold
        }

        func isBlackRow(_ y: Int) -> Bool {
            let xStart = min(ignore, width - 1)
            let xEnd = max(xStart + 1, width - ignore)
            var nonBlack = 0
            let maxAllowed = max(0, (xEnd - xStart) / 30)
            for x in xStart..<xEnd {
                if !isBlackPixel(x: x, y: y) {
                    nonBlack += 1
                    if nonBlack > maxAllowed { return false }
                }
            }
            return true
        }

        func isBlackCol(_ x: Int) -> Bool {
            let yStart = min(ignore, height - 1)
            let yEnd = max(yStart + 1, height - ignore)
            var nonBlack = 0
            let maxAllowed = max(0, (yEnd - yStart) / 30)
            for y in yStart..<yEnd {
                if !isBlackPixel(x: x, y: y) {
                    nonBlack += 1
                    if nonBlack > maxAllowed { return false }
                }
            }
            return true
        }

        var top = 0
        while top < maxV && isBlackRow(top) { top += 1 }
        var bottom = 0
        while bottom < maxV && isBlackRow(height - 1 - bottom) { bottom += 1 }
        var left = 0
        while left < maxH && isBlackCol(left) { left += 1 }
        var right = 0
        while right < maxH && isBlackCol(width - 1 - right) { right += 1 }

        if top + bottom >= Int(Double(height) * 0.8) {
            top = 0
            bottom = 0
        }
        if left + right >= Int(Double(width) * 0.8) {
            left = 0
            right = 0
        }

        return DetectedBorder(top: top, bottom: bottom, left: left, right: right)
    }
}
