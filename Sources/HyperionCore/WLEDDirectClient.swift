import Foundation
import Network
import CoreVideo

/// WLED DDP (Distributed Display Protocol) 数据包构造与边缘 LED 颜色采样器。
/// 协议规范：UDP 端口 4048，10 字节头 + RGB 字节流（单包最大 1440 字节 / 480 LEDs）。
public enum WLEDDDPProtocol {
    public static let headerSize = 10
    public static let maxPayloadBytes = 1440 // 480 * 3

    /// 将单个 DDP 分片原地写入预分配 `packet` 缓冲，避免每帧堆分配。
    public static func writePacket(
        rgbBytes: [UInt8],
        offset: Int,
        length: Int,
        sequence: UInt8,
        isLast: Bool,
        rgbw: Bool = false, baseOffset: Int = 0,
        into packet: inout Data
    ) {
        let totalSize = headerSize + length
        if packet.count != totalSize {
            packet = Data(count: totalSize)
        }
        let seq: UInt8 = sequence & 0x0F
        let flags: UInt8 = isLast ? 0x41 : 0x40
        let off = UInt32(baseOffset + offset)
        let len = UInt16(length)
        packet.withUnsafeMutableBytes { dstRaw in
            guard let dst = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            dst[0] = flags
            dst[1] = seq
            dst[2] = rgbw ? 0x1B : 0x0B
            dst[3] = 0x01
            dst[4] = UInt8((off >> 24) & 0xFF)
            dst[5] = UInt8((off >> 16) & 0xFF)
            dst[6] = UInt8((off >> 8) & 0xFF)
            dst[7] = UInt8(off & 0xFF)
            dst[8] = UInt8((len >> 8) & 0xFF)
            dst[9] = UInt8(len & 0xFF)
            rgbBytes.withUnsafeBytes { srcRaw in
                guard let src = srcRaw.baseAddress else { return }
                memcpy(dst.advanced(by: headerSize), src.advanced(by: offset), length)
            }
        }
    }

    /// 将 RGB 字节数组按 DDP 分片打包。
    public static func buildPackets(rgbBytes: [UInt8], sequence: UInt8 = 0, rgbw: Bool = false, baseOffset: Int = 0) -> [Data] {
        guard !rgbBytes.isEmpty else { return [] }
        var packets: [Data] = []
        var offset = 0
        let total = rgbBytes.count
        let seq: UInt8 = sequence & 0x0F

        while offset < total {
            let chunkLen = min(maxPayloadBytes, total - offset)
            let isLast = (offset + chunkLen) >= total
            var packet = Data()
            writePacket(rgbBytes: rgbBytes, offset: offset, length: chunkLen, sequence: seq, isLast: isLast, rgbw: rgbw, baseOffset: baseOffset, into: &packet)
            packets.append(packet)
            offset += chunkLen
        }
        return packets
    }

    public enum Edge: Sendable, Equatable {
        case top, right, bottom, left

        public var rgb: (UInt8, UInt8, UInt8) {
            switch self {
            case .top: return (255, 25, 25)      // 红
            case .right: return (20, 235, 60)    // 绿
            case .bottom: return (30, 110, 255)  // 蓝
            case .left: return (255, 210, 0)     // 黄
            }
        }
    }

    public struct LEDPosition: Equatable, Sendable {
        /// 归一化坐标 (0...1)，原点在左上角
        public let x: Double
        public let y: Double
        /// 相对于 startOffset=0 时的环上基准索引
        public let baseIndex: Int
        /// 所属屏幕边及在该边上的位置（用于四边分色定位与预览）
        public let edge: Edge
        public let indexInEdge: Int
        public let edgeCount: Int

        public init(
            x: Double,
            y: Double,
            baseIndex: Int,
            edge: Edge = .top,
            indexInEdge: Int = 0,
            edgeCount: Int = 0
        ) {
            self.x = x
            self.y = y
            self.baseIndex = baseIndex
            self.edge = edge
            self.indexInEdge = indexInEdge
            self.edgeCount = edgeCount
        }
    }

    public struct CornerCalibrationResult: Equatable, Sendable {
        public let topCount: Int
        public let rightCount: Int
        public let bottomCount: Int
        public let leftCount: Int
        public let startCorner: WLEDStartCorner
        public let clockwise: Bool
        public let startOffset: Int
        public let leadingBlacklistCount: Int
        public let blacklistStart: Int
        public let blacklistCount: Int
        public let hardwareLEDCount: Int
        public let autoTrimmedExcess: Int
    }

    public enum CornerCalibrationError: LocalizedError, Equatable, Sendable {
        case invalidRingCount
        case indexOutOfRange
        case duplicateCorners
        case invalidCornerOrder

        public var errorDescription: String? {
            switch self {
            case .invalidRingCount:
                return "有效灯珠总数至少需要 4 颗。"
            case .indexOutOfRange:
                return "角点或起止编号超出当前有效灯珠范围。"
            case .duplicateCorners:
                return "四个角点的灯珠编号不能重复。"
            case .invalidCornerOrder:
                return "四个角点未按屏幕四周顺序排列，请检查是否录反了某两个角。"
            }
        }
    }

    /// 根据用户点选的 4 个物理角点编号（及可选的有效起点/终点）反推四边颗数、走向、起点偏移及多余灯珠黑名单。
    /// - 若提供了 `activeStart`（比如物理 #2 即第 3 颗），则 `0..<activeStart` 自动进入黑名单。
    /// - 若提供了 `activeEnd`（重叠前最后一颗），则 `activeEnd+1..<ringLEDCount` 自动进入黑名单；同时有前置与末尾屏蔽时分别写入 `leadingBlacklistCount` 与 `blacklistStart/blacklistCount`。
    /// - 若未提供 `activeEnd`，当跨起点闭合边明显长于其对边（差值 ≥ 3）时，自动按对边对称截断并把多余灯珠写入黑名单。
    public static func computeLayoutFromCorners(
        topLeft: Int,
        topRight: Int,
        bottomRight: Int,
        bottomLeft: Int,
        ringLEDCount: Int,
        activeStart: Int? = nil,
        activeEnd: Int? = nil
    ) -> Result<CornerCalibrationResult, CornerCalibrationError> {
        guard ringLEDCount >= 4 else { return .failure(.invalidRingCount) }
        let start = activeStart ?? 0
        let end = activeEnd ?? (ringLEDCount - 1)
        guard start >= 0 && end >= start && end < ringLEDCount else {
            return .failure(.indexOutOfRange)
        }
        let n = end - start + 1
        guard n >= 4 else { return .failure(.invalidRingCount) }

        let rawCorners = [topLeft, topRight, bottomRight, bottomLeft]
        guard rawCorners.allSatisfy({ $0 >= start && $0 <= end }) else {
            return .failure(.indexOutOfRange)
        }
        let tl = topLeft - start
        let tr = topRight - start
        let br = bottomRight - start
        let bl = bottomLeft - start
        let corners = [tl, tr, br, bl]
        guard Set(corners).count == 4 else { return .failure(.duplicateCorners) }

        let explicitHeadCount = start
        let explicitTailCount = max(0, ringLEDCount - (end + 1))

        func dist(_ a: Int, _ b: Int) -> Int {
            ((b - a) % n + n) % n
        }

        func finalize(
            top: Int, right: Int, bottom: Int, left: Int,
            fromTo: [(from: Int, to: Int, idx: Int)],
            clockwise: Bool
        ) -> CornerCalibrationResult {
            var counts = [top, right, bottom, left] // 0: top, 1: right, 2: bottom, 3: left
            var headBL = explicitHeadCount
            var blStart = 0
            var blCount = 0
            var activeCount = n
            var shiftedBL = bl
            var trimmed = 0

            // 只有前置屏蔽且无末尾屏蔽时，直接复用常规 blacklistStart/blacklistCount 字段
            if explicitHeadCount > 0 && explicitTailCount == 0 {
                headBL = 0
                blStart = 0
                blCount = explicitHeadCount
            } else if explicitTailCount > 0 {
                blStart = end + 1
                blCount = explicitTailCount
            }

            // 未手动指定终点时，检查跨 0 闭合边是否含有明显的重叠多余灯珠
            if activeEnd == nil, let wrapEdge = fromTo.first(where: { $0.from > $0.to }) {
                let oppIdx = (wrapEdge.idx + 2) % 4
                let excess = counts[wrapEdge.idx] - counts[oppIdx]
                if excess >= 3 {
                    let tailPart = n - wrapEdge.from
                    let headPart = wrapEdge.to
                    let candidateActive = n - excess
                    let minCorner = corners.min() ?? 0
                    let maxCorner = corners.max() ?? 0
                    if activeStart == nil && headPart == excess && tailPart == counts[oppIdx] && minCorner >= excess {
                        // 0..<excess 恰好是前端未贴屏幕的多余引线
                        counts[wrapEdge.idx] = counts[oppIdx]
                        activeCount = candidateActive
                        headBL = 0
                        blStart = 0
                        blCount = excess
                        shiftedBL = bl - excess
                        trimmed = excess
                    } else if tailPart >= excess && maxCorner < candidateActive {
                        // 优先按末尾重叠尾灯截断
                        counts[wrapEdge.idx] = counts[oppIdx]
                        activeCount = candidateActive
                        headBL = explicitHeadCount
                        blStart = start + candidateActive
                        blCount = excess
                        trimmed = excess
                    } else if headPart >= excess && minCorner >= excess {
                        counts[wrapEdge.idx] = counts[oppIdx]
                        activeCount = candidateActive
                        headBL = 0
                        blStart = 0
                        blCount = explicitHeadCount + excess
                        shiftedBL = bl - excess
                        trimmed = excess
                    }
                }
            }

            let startOffset = (activeCount - shiftedBL) % activeCount
            return CornerCalibrationResult(
                topCount: counts[0],
                rightCount: counts[1],
                bottomCount: counts[2],
                leftCount: counts[3],
                startCorner: .bottomLeft,
                clockwise: clockwise,
                startOffset: startOffset,
                leadingBlacklistCount: headBL,
                blacklistStart: blStart,
                blacklistCount: blCount,
                hardwareLEDCount: ringLEDCount,
                autoTrimmedExcess: trimmed
            )
        }

        let cwTop = dist(tl, tr)
        let cwRight = dist(tr, br)
        let cwBottom = dist(br, bl)
        let cwLeft = dist(bl, tl)
        if cwTop > 0 && cwRight > 0 && cwBottom > 0 && cwLeft > 0
            && (cwTop + cwRight + cwBottom + cwLeft) == n {
            return .success(finalize(
                top: cwTop, right: cwRight, bottom: cwBottom, left: cwLeft,
                fromTo: [(tl, tr, 0), (tr, br, 1), (br, bl, 2), (bl, tl, 3)],
                clockwise: true
            ))
        }

        let ccwLeft = dist(tl, bl)
        let ccwBottom = dist(bl, br)
        let ccwRight = dist(br, tr)
        let ccwTop = dist(tr, tl)
        if ccwTop > 0 && ccwRight > 0 && ccwBottom > 0 && ccwLeft > 0
            && (ccwTop + ccwRight + ccwBottom + ccwLeft) == n {
            return .success(finalize(
                top: ccwTop, right: ccwRight, bottom: ccwBottom, left: ccwLeft,
                fromTo: [(tr, tl, 0), (br, tr, 1), (bl, br, 2), (tl, bl, 3)],
                clockwise: false
            ))
        }

        return .failure(.invalidCornerOrder)
    }

    /// 按物理输出索引顺序列出未被黑名单屏蔽的物理 LED 索引（黑名单跳过且不消耗画面采样槽位）。
    public static func activePhysicalIndices(layout: WLEDLayoutConfig) -> [Int] {
        let outputCount = max(0, layout.outputLEDCount)
        let targetCount = max(0, layout.totalLEDs)
        guard outputCount > 0, targetCount > 0 else { return [] }
        var indices: [Int] = []
        indices.reserveCapacity(min(outputCount, targetCount))
        for phys in 0..<outputCount {
            if layout.isPhysicalLEDOff(phys) {
                continue
            }
            indices.append(phys)
            if indices.count == targetCount {
                break
            }
        }
        return indices
    }

    /// 返回每颗灯珠在屏幕四边上的归一化位置，按实际发送顺序排列（索引 0 即物理起点灯珠）。
    public static func orderedLEDPositions(layout: WLEDLayoutConfig) -> [LEDPosition] {
        let topN = max(0, min(4096, layout.topCount))
        let rightN = max(0, min(4096, layout.rightCount))
        let bottomN = max(0, min(4096, layout.bottomCount))
        let leftN = max(0, min(4096, layout.leftCount))
        let total = topN + rightN + bottomN + leftN
        guard total > 0 else { return [] }

        typealias RawPos = (Double, Double, Edge, Int, Int)
        func topPos(leftToRight: Bool) -> [RawPos] {
            guard topN > 0 else { return [] }
            return (0..<topN).map { i in
                let idx = leftToRight ? i : (topN - 1 - i)
                return ((Double(idx) + 0.5) / Double(topN), 0.0, .top, idx, topN)
            }
        }
        func bottomPos(leftToRight: Bool) -> [RawPos] {
            guard bottomN > 0 else { return [] }
            return (0..<bottomN).map { i in
                let idx = leftToRight ? i : (bottomN - 1 - i)
                return ((Double(idx) + 0.5) / Double(bottomN), 1.0, .bottom, idx, bottomN)
            }
        }
        func leftPos(topToBottom: Bool) -> [RawPos] {
            guard leftN > 0 else { return [] }
            return (0..<leftN).map { i in
                let idx = topToBottom ? i : (leftN - 1 - i)
                return (0.0, (Double(idx) + 0.5) / Double(leftN), .left, idx, leftN)
            }
        }
        func rightPos(topToBottom: Bool) -> [RawPos] {
            guard rightN > 0 else { return [] }
            return (0..<rightN).map { i in
                let idx = topToBottom ? i : (rightN - 1 - i)
                return (1.0, (Double(idx) + 0.5) / Double(rightN), .right, idx, rightN)
            }
        }

        let base: [RawPos]
        switch (layout.startCorner, layout.clockwise) {
        case (.topLeft, true):
            base = topPos(leftToRight: true) + rightPos(topToBottom: true) + bottomPos(leftToRight: false) + leftPos(topToBottom: false)
        case (.topRight, true):
            base = rightPos(topToBottom: true) + bottomPos(leftToRight: false) + leftPos(topToBottom: false) + topPos(leftToRight: true)
        case (.bottomRight, true):
            base = bottomPos(leftToRight: false) + leftPos(topToBottom: false) + topPos(leftToRight: true) + rightPos(topToBottom: true)
        case (.bottomLeft, true):
            base = leftPos(topToBottom: false) + topPos(leftToRight: true) + rightPos(topToBottom: true) + bottomPos(leftToRight: false)
        case (.topLeft, false):
            base = leftPos(topToBottom: true) + bottomPos(leftToRight: true) + rightPos(topToBottom: false) + topPos(leftToRight: false)
        case (.topRight, false):
            base = topPos(leftToRight: false) + leftPos(topToBottom: true) + bottomPos(leftToRight: true) + rightPos(topToBottom: false)
        case (.bottomRight, false):
            base = rightPos(topToBottom: false) + topPos(leftToRight: false) + leftPos(topToBottom: true) + bottomPos(leftToRight: true)
        case (.bottomLeft, false):
            base = bottomPos(leftToRight: true) + rightPos(topToBottom: false) + topPos(leftToRight: false) + leftPos(topToBottom: true)
        }

        let offset = layout.normalizedStartOffset
        return (0..<base.count).map { i in
            let baseIdx = (i + offset) % base.count
            let pt = base[baseIdx]
            return LEDPosition(x: pt.0, y: pt.1, baseIndex: baseIdx, edge: pt.2, indexInEdge: pt.3, edgeCount: pt.4)
        }
    }

    /// 零拷贝直采：直接从 `32BGRA` 像素缓冲区按四边矩形采样（支持活动黑边偏移），
    /// 完全跳过整图 `BGRA→RGB` 转换与中间 `Data` 拷贝。
    public static func sampleEdgeLEDsBGRA(
        baseAddress: UnsafeRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        bytesPerRow: Int,
        border: DetectedBorder,
        layout: WLEDLayoutConfig,
        lut: ColorLUT,
        into out: inout [UInt8]
    ) {
        var scratch = [(UInt8, UInt8, UInt8)]()
        sampleEdgeLEDsBGRA(
            baseAddress: baseAddress,
            srcWidth: srcWidth,
            srcHeight: srcHeight,
            bytesPerRow: bytesPerRow,
            border: border,
            layout: layout,
            lut: lut,
            scratch: &scratch,
            into: &out
        )
    }

    /// 复用 `scratch` 临时数组的零拷贝直采重载（热路径零堆分配）。
    public static func sampleEdgeLEDsBGRA(
        baseAddress: UnsafeRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        bytesPerRow: Int,
        border: DetectedBorder,
        layout: WLEDLayoutConfig,
        lut: ColorLUT,
        scratch baseOrdered: inout [(UInt8, UInt8, UInt8)],
        into out: inout [UInt8]
    ) {
        let validBorder = !border.isZero
            && (srcWidth - border.left - border.right) >= max(8, srcWidth / 4)
            && (srcHeight - border.top - border.bottom) >= max(8, srcHeight / 4)
        let originX = validBorder ? border.left : 0
        let originY = validBorder ? border.top : 0
        let width = validBorder ? (srcWidth - border.left - border.right) : srcWidth
        let height = validBorder ? (srcHeight - border.top - border.bottom) : srcHeight

        guard width > 0, height > 0, layout.totalLEDs > 0 else {
            out.removeAll(keepingCapacity: true)
            return
        }

        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        let hRatio = max(0.02, min(0.35, layout.hDepthRatio))
        let vRatio = max(0.02, min(0.35, layout.vDepthRatio))
        let depthH = max(1, Int((Double(height) * hRatio).rounded()))
        let depthW = max(1, Int((Double(width) * vRatio).rounded()))

        func avgRect(x0: Int, y0: Int, x1: Int, y1: Int) -> (UInt8, UInt8, UInt8) {
            let sx = originX + max(0, min(width - 1, x0))
            let ex = originX + max(max(0, min(width - 1, x0)) + 1, min(width, x1))
            let sy = originY + max(0, min(height - 1, y0))
            let ey = originY + max(max(0, min(height - 1, y0)) + 1, min(height, y1))
            var rSum = 0
            var gSum = 0
            var bSum = 0
            var count = 0
            for y in sy..<ey {
                let row = y * bytesPerRow
                for x in sx..<ex {
                    let idx = row + x * 4
                    bSum += lut.sampleTable[Int(ptr[idx])]
                    gSum += lut.sampleTable[Int(ptr[idx + 1])]
                    rSum += lut.sampleTable[Int(ptr[idx + 2])]
                    count += 1
                }
            }
            guard count > 0 else { return (0, 0, 0) }
            let avgR = lut.finishSample(sum: rSum, count: count)
            let avgG = lut.finishSample(sum: gSum, count: count)
            let avgB = lut.finishSample(sum: bSum, count: count)
            return lut.transform(r: avgR, g: avgG, b: avgB)
        }

        let topN = max(0, min(4096, layout.topCount))
        let rightN = max(0, min(4096, layout.rightCount))
        let bottomN = max(0, min(4096, layout.bottomCount))
        let leftN = max(0, min(4096, layout.leftCount))
        let total = topN + rightN + bottomN + leftN
        guard total > 0 else {
            out.removeAll(keepingCapacity: true)
            return
        }

        baseOrdered.removeAll(keepingCapacity: true)
        if baseOrdered.capacity < total {
            baseOrdered.reserveCapacity(total)
        }

        func appendTop(leftToRight: Bool) {
            for i in 0..<topN {
                let idx = leftToRight ? i : (topN - 1 - i)
                let x0 = idx * width / topN
                let x1 = max(x0 + 1, (idx + 1) * width / topN)
                baseOrdered.append(avgRect(x0: x0, y0: 0, x1: x1, y1: depthH))
            }
        }
        func appendBottom(leftToRight: Bool) {
            for i in 0..<bottomN {
                let idx = leftToRight ? i : (bottomN - 1 - i)
                let x0 = idx * width / bottomN
                let x1 = max(x0 + 1, (idx + 1) * width / bottomN)
                baseOrdered.append(avgRect(x0: x0, y0: height - depthH, x1: x1, y1: height))
            }
        }
        func appendLeft(topToBottom: Bool) {
            for i in 0..<leftN {
                let idx = topToBottom ? i : (leftN - 1 - i)
                let y0 = idx * height / leftN
                let y1 = max(y0 + 1, (idx + 1) * height / leftN)
                baseOrdered.append(avgRect(x0: 0, y0: y0, x1: depthW, y1: y1))
            }
        }
        func appendRight(topToBottom: Bool) {
            for i in 0..<rightN {
                let idx = topToBottom ? i : (rightN - 1 - i)
                let y0 = idx * height / rightN
                let y1 = max(y0 + 1, (idx + 1) * height / rightN)
                baseOrdered.append(avgRect(x0: width - depthW, y0: y0, x1: width, y1: y1))
            }
        }

        switch (layout.startCorner, layout.clockwise) {
        case (.topLeft, true):
            appendTop(leftToRight: true); appendRight(topToBottom: true); appendBottom(leftToRight: false); appendLeft(topToBottom: false)
        case (.topRight, true):
            appendRight(topToBottom: true); appendBottom(leftToRight: false); appendLeft(topToBottom: false); appendTop(leftToRight: true)
        case (.bottomRight, true):
            appendBottom(leftToRight: false); appendLeft(topToBottom: false); appendTop(leftToRight: true); appendRight(topToBottom: true)
        case (.bottomLeft, true):
            appendLeft(topToBottom: false); appendTop(leftToRight: true); appendRight(topToBottom: true); appendBottom(leftToRight: false)
        case (.topLeft, false):
            appendLeft(topToBottom: true); appendBottom(leftToRight: true); appendRight(topToBottom: false); appendTop(leftToRight: false)
        case (.topRight, false):
            appendTop(leftToRight: false); appendLeft(topToBottom: true); appendBottom(leftToRight: true); appendRight(topToBottom: false)
        case (.bottomRight, false):
            appendRight(topToBottom: false); appendTop(leftToRight: false); appendLeft(topToBottom: true); appendBottom(leftToRight: true)
        case (.bottomLeft, false):
            appendBottom(leftToRight: true); appendRight(topToBottom: false); appendTop(leftToRight: false); appendLeft(topToBottom: true)
        }

        let offset = layout.normalizedStartOffset
        let outputByteCount = layout.outputLEDCount * 3
        if out.count != outputByteCount {
            out = [UInt8](repeating: 0, count: outputByteCount)
        } else {
            _ = out.withUnsafeMutableBytes { memset($0.baseAddress!, 0, outputByteCount) }
        }

        let outputCount = layout.outputLEDCount
        var sampleIdx = 0
        for phys in 0..<outputCount {
            if layout.isPhysicalLEDOff(phys) {
                continue
            }
            guard sampleIdx < baseOrdered.count else { break }
            let (r, g, b) = baseOrdered[(sampleIdx + offset) % baseOrdered.count]
            let idx = phys * 3
            out[idx] = r
            out[idx + 1] = g
            out[idx + 2] = b
            sampleIdx += 1
        }
    }

    /// 从降采样后的 RGB24 图像四边采样出灯珠顺序的 RGB 字节数组（使用预计算 LUT，零 pow 开销）。
    public static func sampleEdgeLEDs(
        rgbData: Data,
        width: Int,
        height: Int,
        layout: WLEDLayoutConfig,
        lut: ColorLUT
    ) -> [UInt8] {
        guard width > 0, height > 0, rgbData.count >= width * height * 3, layout.totalLEDs > 0 else {
            return []
        }

        let hRatio = max(0.02, min(0.35, layout.hDepthRatio))
        let vRatio = max(0.02, min(0.35, layout.vDepthRatio))
        let depthH = max(1, Int((Double(height) * hRatio).rounded()))
        let depthW = max(1, Int((Double(width) * vRatio).rounded()))

        return rgbData.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)

            func avgRect(x0: Int, y0: Int, x1: Int, y1: Int) -> (UInt8, UInt8, UInt8) {
                let sx = max(0, min(width - 1, x0))
                let ex = max(sx + 1, min(width, x1))
                let sy = max(0, min(height - 1, y0))
                let ey = max(sy + 1, min(height, y1))
                var rSum = 0
                var gSum = 0
                var bSum = 0
                var count = 0
                for y in sy..<ey {
                    let row = y * width * 3
                    for x in sx..<ex {
                        let idx = row + x * 3
                        rSum += lut.sampleTable[Int(ptr[idx])]
                        gSum += lut.sampleTable[Int(ptr[idx + 1])]
                        bSum += lut.sampleTable[Int(ptr[idx + 2])]
                        count += 1
                    }
                }
                guard count > 0 else { return (0, 0, 0) }
                let avgR = lut.finishSample(sum: rSum, count: count)
                let avgG = lut.finishSample(sum: gSum, count: count)
                let avgB = lut.finishSample(sum: bSum, count: count)
                return lut.transform(r: avgR, g: avgG, b: avgB)
            }

            func sampleTop(leftToRight: Bool) -> [(UInt8, UInt8, UInt8)] {
                let n = max(0, min(4096, layout.topCount))
                guard n > 0 else { return [] }
                return (0..<n).map { i in
                    let idx = leftToRight ? i : (n - 1 - i)
                    let x0 = idx * width / n
                    let x1 = max(x0 + 1, (idx + 1) * width / n)
                    return avgRect(x0: x0, y0: 0, x1: x1, y1: depthH)
                }
            }

            func sampleBottom(leftToRight: Bool) -> [(UInt8, UInt8, UInt8)] {
                let n = max(0, min(4096, layout.bottomCount))
                guard n > 0 else { return [] }
                return (0..<n).map { i in
                    let idx = leftToRight ? i : (n - 1 - i)
                    let x0 = idx * width / n
                    let x1 = max(x0 + 1, (idx + 1) * width / n)
                    return avgRect(x0: x0, y0: height - depthH, x1: x1, y1: height)
                }
            }

            func sampleLeft(topToBottom: Bool) -> [(UInt8, UInt8, UInt8)] {
                let n = max(0, min(4096, layout.leftCount))
                guard n > 0 else { return [] }
                return (0..<n).map { i in
                    let idx = topToBottom ? i : (n - 1 - i)
                    let y0 = idx * height / n
                    let y1 = max(y0 + 1, (idx + 1) * height / n)
                    return avgRect(x0: 0, y0: y0, x1: depthW, y1: y1)
                }
            }

            func sampleRight(topToBottom: Bool) -> [(UInt8, UInt8, UInt8)] {
                let n = max(0, min(4096, layout.rightCount))
                guard n > 0 else { return [] }
                return (0..<n).map { i in
                    let idx = topToBottom ? i : (n - 1 - i)
                    let y0 = idx * height / n
                    let y1 = max(y0 + 1, (idx + 1) * height / n)
                    return avgRect(x0: width - depthW, y0: y0, x1: width, y1: y1)
                }
            }

            let baseOrdered: [(UInt8, UInt8, UInt8)]
            switch (layout.startCorner, layout.clockwise) {
            case (.topLeft, true):
                baseOrdered = sampleTop(leftToRight: true) + sampleRight(topToBottom: true) + sampleBottom(leftToRight: false) + sampleLeft(topToBottom: false)
            case (.topRight, true):
                baseOrdered = sampleRight(topToBottom: true) + sampleBottom(leftToRight: false) + sampleLeft(topToBottom: false) + sampleTop(leftToRight: true)
            case (.bottomRight, true):
                baseOrdered = sampleBottom(leftToRight: false) + sampleLeft(topToBottom: false) + sampleTop(leftToRight: true) + sampleRight(topToBottom: true)
            case (.bottomLeft, true):
                baseOrdered = sampleLeft(topToBottom: false) + sampleTop(leftToRight: true) + sampleRight(topToBottom: true) + sampleBottom(leftToRight: false)
            case (.topLeft, false):
                baseOrdered = sampleLeft(topToBottom: true) + sampleBottom(leftToRight: true) + sampleRight(topToBottom: false) + sampleTop(leftToRight: false)
            case (.topRight, false):
                baseOrdered = sampleTop(leftToRight: false) + sampleLeft(topToBottom: true) + sampleBottom(leftToRight: true) + sampleRight(topToBottom: false)
            case (.bottomRight, false):
                baseOrdered = sampleRight(topToBottom: false) + sampleTop(leftToRight: false) + sampleLeft(topToBottom: true) + sampleBottom(leftToRight: true)
            case (.bottomLeft, false):
                baseOrdered = sampleBottom(leftToRight: true) + sampleRight(topToBottom: false) + sampleTop(leftToRight: false) + sampleLeft(topToBottom: true)
            }

            let offset = layout.normalizedStartOffset
            let outputCount = layout.outputLEDCount

            var out = [UInt8](repeating: 0, count: outputCount * 3)
            var sampleIdx = 0
            for phys in 0..<outputCount {
                if layout.isPhysicalLEDOff(phys) {
                    continue // 黑名单灯珠保持全黑且不消耗画面采样槽位
                }
                guard sampleIdx < baseOrdered.count else { break }
                let (r, g, b) = baseOrdered[(sampleIdx + offset) % baseOrdered.count]
                let idx = phys * 3
                out[idx] = r
                out[idx + 1] = g
                out[idx + 2] = b
                sampleIdx += 1
            }
            return out
        }
    }
}

/// 静止帧去重与保活闸门：避免桌面无变化时持续发送重复 UDP 包，同时按固定间隔发送保活防止 WLED live timeout。
public struct DDPFrameGate: Sendable {
    public let keepAliveInterval: TimeInterval
    private var lastSentRGB: [UInt8] = []
    private var lastSentTime: TimeInterval = -.infinity

    public init(keepAliveInterval: TimeInterval = 0.5) {
        self.keepAliveInterval = keepAliveInterval
    }

    public mutating func reset() {
        lastSentRGB.removeAll(keepingCapacity: true)
        lastSentTime = -.infinity
    }

    public mutating func shouldSend(_ rgbBytes: [UInt8], now: TimeInterval) -> Bool {
        if rgbBytes != lastSentRGB || (now - lastSentTime) >= keepAliveInterval {
            if lastSentRGB.count != rgbBytes.count {
                lastSentRGB = rgbBytes
            } else {
                for i in 0..<rgbBytes.count {
                    lastSentRGB[i] = rgbBytes[i]
                }
            }
            lastSentTime = now
            return true
        }
        return false
    }
}

/// WLED 直连 DDP UDP 客户端。
/// 特性：
/// - 预计算 256 项 RGB 校色 LUT（零运行时 pow，仅校色参数变化时重建）
/// - 独立固定频率平滑输出定时器（收敛后停止重复发包，仅周期保活）
/// - 复用采样/平滑/DDP 封包缓冲，零热路径堆分配
public final class WLEDDirectClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.hyperionswift.wled", qos: .userInitiated)
    private let smoothingEngine = SmoothingEngine()

    private var connection: NWConnection?
    private var serverConfig: WLEDServerConfig?
    private var calibration = ColorCalibrationConfig()
    private var smoothingConfig = SmoothingConfig()
    private var lut = ColorLUT(calibration: ColorCalibrationConfig())

    private var outputTimer: DispatchSourceTimer?
    private var latestRGB: [UInt8] = []
    private var latestFloat: [Double] = []
    private var pendingFloat: [Double] = []
    private var sampleFloat: [Double] = []
    private var sampler = LEDPrecisionSampler()
    private var snapshotCalibration = ColorCalibrationConfig()
    private var segmentSampler = SegmentSampler()
    private var route = WLEDOutputRoute()
    private var clock = LEDOutputClock()
    private var sampleGeneration: UInt64 = 0
    private var pendingTime: UInt64 = 0
    private var latestTime: UInt64 = 0
    private var epoch: UInt64 = 0
    private struct ScheduledFrame {
        let due: UInt64
        let stamp: UInt64
        let bytes: [UInt8]
        let values: [Double]
    }
    private var scheduled = [ScheduledFrame]()
    private var deadlineTimer: DispatchSourceTimer?
    struct DeliveryCounters {
        var sent = 0
        var coalesced = 0
        var expired = 0
        var unchanged = 0
        var idleTicks = 0
    }
    private var delivery = DeliveryCounters()
    func deliveryCounters() -> DeliveryCounters { paramLock.withLock { delivery } }
    private var countFrames = false
    private var latencyProbe: LatencyProbe?

    func setFrameCounting(_ enabled: Bool) {
        paramLock.withLock {
            countFrames = enabled
            delivery.sent = 0
        }
    }

    func beginLatencyTest(start: UInt64, deadline: UInt64) {
        paramLock.withLock { latencyProbe = LatencyProbe(start: start, deadline: deadline) }
    }

    func cancelLatencyTest() {
        paramLock.withLock { latencyProbe = nil }
    }

    func finishLatencyTest() -> LatencySummary? {
        let samples = paramLock.withLock {
            defer { latencyProbe = nil }
            return latencyProbe?.samples ?? []
        }
        // Sorting happens once, after detaching the buffer from the network queue.
        return LatencySummary(samples)
    }

    // 仅网络队列使用；与 HTTP 确认所需的异步 UDP 完成证据分开。
    private var hasQueuedInitialScreenFrame = false
    private var reconnectWork: DispatchWorkItem?
    private var reconnectDelay: TimeInterval = 1
    private var sequence: UInt8 = 1
    private var isRunning = false
    private var pausedForOverride = false

    // 采集线程参数快照与复用缓冲（彻底避免跨线程竞态与每帧堆分配）
    private let paramLock = NSLock()
    private var snapshotLayout = WLEDLayoutConfig()
    private var snapshotLUT = ColorLUT(calibration: ColorCalibrationConfig())
    private var snapshotSmoothingEnabled = false
    private var snapshotActive = false
    private var startupEvidence: DDPFirstFrameEvidence?

    private let captureSampleLock = NSLock()
    private var captureBaseScratch: [(UInt8, UInt8, UInt8)] = []
    private var captureRGBScratch: [UInt8] = []
    private var pendingRGB: [UInt8] = []
    private var hasPendingRGB = false
    private var drainScheduled = false
    private var smoothOutScratch: [UInt8] = []
    private var packetScratch = Data()
    private var frameGate = DDPFrameGate(keepAliveInterval: 0.5)

    public var onStatusChanged: ((ConnectionStatus) -> Void)?
    public var onFrameSent: (() -> Void)?

    public init() {}

    public func start(
        server: WLEDServerConfig,
        calibration: ColorCalibrationConfig,
        smoothing: SmoothingConfig
    ) {
        start(server: server, calibration: calibration, smoothing: smoothing, route: .init(), clock: .init())
    }

    func start(server: WLEDServerConfig, calibration: ColorCalibrationConfig, smoothing: SmoothingConfig,
               route: WLEDOutputRoute, clock: LEDOutputClock) {
        queue.async { [weak self] in
            guard let self else { return }
            self.serverConfig = server
            self.clock = clock
            self.calibration = calibration
            self.smoothingConfig = smoothing
            self.lut = ColorLUT(calibration: calibration)
            self.isRunning = true
            self.pausedForOverride = false
            self.frameGate.reset()
            self.paramLock.withLock {
                self.route = route
                self.delivery = DeliveryCounters()
                self.latencyProbe = nil
                self.sampleGeneration &+= 1
                self.hasPendingRGB = false
                self.snapshotCalibration = calibration
                self.snapshotLayout = server.layout
                self.snapshotLUT = self.lut
                self.snapshotSmoothingEnabled = smoothing.enabled
                self.snapshotActive = true
                self.startupEvidence = nil
                self.drainScheduled = false
            }
            self.smoothingEngine.reset()

            self.latestRGB.removeAll()
            self.latestFloat.removeAll()
            self.latestTime = 0
            self.invalidateOutput()
            self.reconnectDelay = 1
            self.connectUDP()
        }
    }

    private func connectUDP() {
        guard isRunning, let server = serverConfig, let port = NWEndpoint.Port(rawValue: server.ddpPort) else { return }
        reconnectWork?.cancel()
        stopTimer()
        connection?.cancel()
        invalidateOutput()
        frameGate.reset()
        hasQueuedInitialScreenFrame = false
        paramLock.withLock { startupEvidence = nil }
        let conn = NWConnection(host: NWEndpoint.Host(server.host), port: port, using: .udp)
        connection = conn
        onStatusChanged?(.connecting)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, conn === self.connection else { return }
            switch state {
            case .ready:
                self.reconnectDelay = 1
                self.onStatusChanged?(.connected(detail: "UDP 本地就绪 \(server.host):\(server.ddpPort)"))
                self.startTimer()
                // 即使画面先于 UDP 就绪，也从同一个最新屏幕帧初始化输出和平滑状态。
                self.sendInitialScreenFrameIfReady()
            case .failed(let error), .waiting(let error):
                self.recoverUDP(reason: error.wglowMessage)
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func recoverUDP(reason: String) {
        guard isRunning, connection != nil else { return }
        connection?.cancel()
        connection = nil
        hasQueuedInitialScreenFrame = false
        paramLock.withLock { startupEvidence = nil }
        stopTimer()
        onStatusChanged?(.failed(reason))
        reconnectWork?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(15, reconnectDelay * 2)
        let work = DispatchWorkItem { [weak self] in self?.connectUDP() }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    public func updateLiveParameters(
        layout: WLEDLayoutConfig,
        calibration: ColorCalibrationConfig,
        smoothing: SmoothingConfig
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let layoutChanged = self.serverConfig?.layout != layout
            self.serverConfig?.layout = layout
            let calibrationChanged = (calibration != self.calibration)
            if calibrationChanged {
                self.calibration = calibration
                self.lut = ColorLUT(calibration: calibration)
            }
            self.paramLock.withLock {
                self.sampleGeneration &+= 1
                self.hasPendingRGB = false
                self.snapshotCalibration = calibration
                self.snapshotLayout = layout
                if calibrationChanged {
                    self.snapshotLUT = self.lut
                }
                self.snapshotSmoothingEnabled = smoothing.enabled
            }
            self.frameGate.reset()
            if layoutChanged || calibrationChanged {
                self.latestRGB.removeAll()
                self.latestFloat.removeAll()
                self.invalidateOutput()
                self.hasQueuedInitialScreenFrame = false
                self.smoothingEngine.reset()
            }

            let freqChanged = abs(self.smoothingConfig.updateFrequencyHz - smoothing.updateFrequencyHz) > 0.5
            let enabledChanged = self.smoothingConfig.enabled != smoothing.enabled
            self.smoothingConfig = smoothing
            if enabledChanged {
                self.invalidateOutput()
                self.hasQueuedInitialScreenFrame = false
                self.smoothingEngine.reset()
            }

            if self.isRunning, self.connection?.state == .ready, (freqChanged || enabledChanged) {
                self.startTimer()
            }
        }
    }

    /// 暂停/恢复发送 DDP 实时包（用于查看 WLED 内置特效时避免覆盖）。
    public func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pausedForOverride = paused
            self.frameGate.reset()
            self.hasQueuedInitialScreenFrame = false
            self.latestRGB.removeAll()
            self.latestFloat.removeAll()
            self.invalidateOutput()
            self.smoothingEngine.reset()
            self.paramLock.withLock {
                self.sampleGeneration &+= 1
                self.snapshotActive = self.isRunning && !paused
                self.startupEvidence = nil
                if paused {
                    self.hasPendingRGB = false
                }
            }
        }
    }

    /// Wait until pending frames have been dropped before an HTTP override.
    func setPausedAndWait(_ paused: Bool) async {
        setPaused(paused)
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// 向 WLED 发送起点灯珠定位图样：#0 红、#1 绿、#2 蓝、最后一颗黄，其余微弱暗蓝（方便肉眼确认物理起点与走向）。
    public static func buildStartLocatorPattern(totalLEDs: Int) -> [UInt8] {
        guard totalLEDs > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: totalLEDs * 3)
        for i in 0..<totalLEDs {
            let idx = i * 3
            if i == 0 {
                bytes[idx] = 255; bytes[idx + 1] = 20; bytes[idx + 2] = 20      // 红：#0 起点
            } else if i == 1 {
                bytes[idx] = 20; bytes[idx + 1] = 255; bytes[idx + 2] = 20      // 绿：#1
            } else if i == 2 {
                bytes[idx] = 30; bytes[idx + 1] = 100; bytes[idx + 2] = 255     // 蓝：#2
            } else if i == totalLEDs - 1 {
                bytes[idx] = 255; bytes[idx + 1] = 200; bytes[idx + 2] = 0      // 黄：终点
            } else {
                bytes[idx] = 4; bytes[idx + 1] = 4; bytes[idx + 2] = 10         // 极暗微光辅助数灯珠
            }
        }
        return bytes
    }

    /// 四边分色定位图样（上红 / 右绿 / 下蓝 / 左黄），与 `sampleEdgeLEDsBGRA` 和 `blacklist` 完全一致。
    /// - 每条边首尾转角灯珠为全亮纯色，中间灯珠约 60% 亮度，每第 5 颗略微提亮混白作刻度。
    /// - `pulseOn == true` 时第一颗未屏蔽的灯珠闪纯白。
    /// - 黑名单区间及末尾补齐灯珠保持熄灭。
    public static func buildEdgeLocatorPattern(layout: WLEDLayoutConfig, pulseOn: Bool) -> [UInt8] {
        let outputCount = max(1, layout.outputLEDCount)
        var bytes = [UInt8](repeating: 0, count: outputCount * 3)
        let positions = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
        var sampleIdx = 0

        for phys in 0..<outputCount {
            if layout.isPhysicalLEDOff(phys) {
                continue
            }
            guard sampleIdx < positions.count else { break }
            let idx = phys * 3
            if sampleIdx == 0 && pulseOn {
                bytes[idx] = 255
                bytes[idx + 1] = 255
                bytes[idx + 2] = 255
                sampleIdx += 1
                continue
            }
            let pos = positions[sampleIdx]
            let (br, bg, bb) = pos.edge.rgb
            let isBoundary = pos.edgeCount >= 2 && (pos.indexInEdge == 0 || pos.indexInEdge == pos.edgeCount - 1)
            let isTick = !isBoundary && pos.edgeCount >= 6 && ((pos.indexInEdge + 1) % 5 == 0)
            if isBoundary {
                bytes[idx] = br
                bytes[idx + 1] = bg
                bytes[idx + 2] = bb
            } else if isTick {
                bytes[idx] = UInt8(min(255, Int(br) + 60))
                bytes[idx + 1] = UInt8(min(255, Int(bg) + 60))
                bytes[idx + 2] = UInt8(min(255, Int(bb) + 60))
            } else {
                bytes[idx] = UInt8(Int(br) * 3 / 5)
                bytes[idx + 1] = UInt8(Int(bg) * 3 / 5)
                bytes[idx + 2] = UInt8(Int(bb) * 3 / 5)
            }
            sampleIdx += 1
        }
        return bytes
    }

    /// 四角向导单颗白灯游标图样：其余灯珠保持极暗蓝光，便于肉眼精准锁定当前索引位置。
    public static func buildCursorLocatorPattern(outputLEDCount: Int, cursorIndex: Int) -> [UInt8] {
        let count = max(1, outputLEDCount)
        let cursor = max(0, min(count - 1, cursorIndex))
        var bytes = [UInt8](repeating: 0, count: count * 3)
        for i in 0..<count {
            let idx = i * 3
            if i == cursor {
                bytes[idx] = 255
                bytes[idx + 1] = 255
                bytes[idx + 2] = 255
            } else {
                bytes[idx] = 0
                bytes[idx + 1] = 0
                bytes[idx + 2] = 10
            }
        }
        return bytes
    }

    /// 一次性发送自定义 DDP 图样（即使未启动抓屏也能测试定位灯珠）。
    public static func sendOneShotPattern(server: WLEDServerConfig, rgbBytes: [UInt8]) {
        guard !rgbBytes.isEmpty, let port = NWEndpoint.Port(rawValue: server.ddpPort) else { return }
        let q = DispatchQueue(label: "com.hyperionswift.wled.oneshot")
        let conn = NWConnection(host: NWEndpoint.Host(server.host), port: port, using: .udp)
        conn.stateUpdateHandler = { state in
            if state == .ready {
                let packets = WLEDDDPProtocol.buildPackets(rgbBytes: rgbBytes, sequence: 1)
                for (i, packet) in packets.enumerated() {
                    let isLast = i == packets.count - 1
                    conn.send(content: packet, completion: .contentProcessed { _ in
                        if isLast {
                            conn.cancel()
                        }
                    })
                }
            } else if case .failed = state {
                conn.cancel()
            }
        }
        conn.start(queue: q)
    }

    /// 直接发送当前已连接的 DDP 连接上的自定义图样（用于定位模式持续保持，不被 WLED 超时覆盖）。
    public func sendRawPattern(_ rgbBytes: [UInt8]) {
        queue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.frameGate.reset()
            self.sendRGB(self.route.pattern(rgbBytes), force: true)
        }
    }

    public func stop() {
        queue.async { self.stopInternal() }
    }

    public func stopAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopInternal()
                continuation.resume()
            }
        }
    }

    private func stopInternal() {
        isRunning = false
        pausedForOverride = false
        frameGate.reset()
        hasQueuedInitialScreenFrame = false
        latestRGB.removeAll()
        latestFloat.removeAll()
        invalidateOutput()
        paramLock.withLock {
            snapshotActive = false
            latencyProbe = nil
            countFrames = false
            startupEvidence = nil
            hasPendingRGB = false
            drainScheduled = false
        }
        reconnectWork?.cancel()
        reconnectWork = nil
        stopTimer()
        connection?.cancel()
        connection = nil
        smoothingEngine.reset()
        onStatusChanged?(.disconnected)
    }

    /// 直接对已锁定的 `32BGRA` 像素内存做零拷贝采样（免重复 Lock/Unlock 与堆分配）。
    public func submitLockedBGRABuffer(
        baseAddress: UnsafeRawPointer,
        srcWidth: Int,
        srcHeight: Int,
        bytesPerRow: Int,
        border: DetectedBorder,
        hdr: [SIMD3<Float>]? = nil,
        pqExposure: Double? = nil,
        sdrBlend: Double = 0,
        captured: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let (active, layout, lut, color, output, revision) = paramLock.withLock {
            (snapshotActive, snapshotLayout, snapshotLUT, snapshotCalibration, route, sampleGeneration)
        }
        guard active, srcWidth > 0, srcHeight > 0,
              output.length == nil || output.length == layout.outputLEDCount else { return }

        captureSampleLock.lock()
        let precise = !output.spans.isEmpty || color.highPrecision == true || color.cube != nil || pqExposure != nil || hdr != nil || output.channels == 4
        if !output.spans.isEmpty {
            segmentSampler.sample(output, base: baseAddress, width: srcWidth, height: srcHeight, stride: bytesPerRow,
                hdr: hdr, exposure: pqExposure, sdrBlend: sdrBlend, border: border, layout: layout, calibration: color, into: &sampleFloat)
        } else if precise {
            sampler.sample(base: baseAddress, width: srcWidth, height: srcHeight, stride: bytesPerRow,
                           hdr: hdr, pqExposure: pqExposure, sdrBlend: sdrBlend, border: border, layout: layout, calibration: color,
                           whiteMix: output.whiteMix, whiteGain: output.whiteGain, into: &sampleFloat)
        } else {
            WLEDDDPProtocol.sampleEdgeLEDsBGRA(
                baseAddress: baseAddress, srcWidth: srcWidth, srcHeight: srcHeight,
                bytesPerRow: bytesPerRow, border: border, layout: layout, lut: lut,
                scratch: &captureBaseScratch, into: &captureRGBScratch
            )
        }
        var shouldDispatch = false
        if precise ? !sampleFloat.isEmpty : !captureRGBScratch.isEmpty {
            shouldDispatch = paramLock.withLock { () -> Bool in
                guard snapshotActive, sampleGeneration == revision else { return false }
                if hasPendingRGB { delivery.coalesced += 1 }
                pendingTime = captured
                if precise {
                    swap(&pendingFloat, &sampleFloat)
                    pendingRGB.removeAll(keepingCapacity: true)
                } else {
                    swap(&pendingRGB, &captureRGBScratch)
                    pendingFloat.removeAll(keepingCapacity: true)
                }
                hasPendingRGB = true
                if !drainScheduled {
                    drainScheduled = true
                    return true
                }
                return false
            }
        }
        captureSampleLock.unlock()

        if shouldDispatch {
            queue.async { [weak self] in
                self?.drainPendingFrame()
            }
        }
    }

    /// 直接在采集线程对 `CVPixelBuffer` (`32BGRA`) 做零拷贝边缘采样，跳过整图 RGB 转换与堆拷贝。
    public func submitPixelBuffer(_ pixelBuffer: CVPixelBuffer, border: DetectedBorder) {
        let active = paramLock.withLock { snapshotActive }
        guard active else { return }

        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0 else { return }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        submitLockedBGRABuffer(
            baseAddress: base,
            srcWidth: srcW,
            srcHeight: srcH,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            border: border
        )
    }

    private func drainPendingFrame() {
        let frame = paramLock.withLock { () -> ([UInt8], [Double], UInt64)? in
            drainScheduled = false
            guard hasPendingRGB else { return nil }
            hasPendingRGB = false
            return (pendingRGB, pendingFloat, pendingTime)
        }
        guard let (bytes, values, stamp) = frame, isRunning, !pausedForOverride else { return }
        let due = clock.deadline(stamp)
        if scheduled.isEmpty && due <= DispatchTime.now().uptimeNanoseconds {
            consume(bytes, values, stamp)
            return
        }
        // At 120 fps and 500 ms of compensation at most 62 frames are needed.
        if scheduled.count >= 64 {
            scheduled.removeFirst()
            paramLock.withLock { delivery.expired += 1 }
        }
        scheduled.append(ScheduledFrame(due: due, stamp: stamp, bytes: bytes, values: values))
        if scheduled.count == 1 { armDeadline() }
    }

    private func armDeadline() {
        guard let first = scheduled.first else { return }
        if deadlineTimer == nil {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.setEventHandler { [weak self] in self?.deliverDueFrame() }
            deadlineTimer = timer
            timer.resume()
        }
        deadlineTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: first.due), leeway: .microseconds(100))
    }

    private func deliverDueFrame() {
        let now = DispatchTime.now().uptimeNanoseconds
        // If the process was descheduled, skip expired frames rather than flooding WLED.
        if let index = scheduled.lastIndex(where: { $0.due <= now }) {
            if index > 0 { paramLock.withLock { delivery.expired += index } }
            let frame = scheduled[index]
            scheduled.removeFirst(index + 1)
            consume(frame.bytes, frame.values, frame.stamp)
        }
        armDeadline()
    }

    private func invalidateOutput() {
        epoch &+= 1
        deadlineTimer?.cancel()
        deadlineTimer = nil
        scheduled.removeAll(keepingCapacity: true)
    }

    private func consume(_ bytes: [UInt8], _ values: [Double], _ stamp: UInt64) {
        guard isRunning, !pausedForOverride, stamp >= latestTime else { return }
        latestTime = stamp
        latestRGB = bytes
        latestFloat = values
        if !hasQueuedInitialScreenFrame {
            sendInitialScreenFrameIfReady()
        } else if smoothingConfig.enabled {
            if values.isEmpty { smoothingEngine.setTarget(bytes) }
            else { smoothingEngine.setFloatingTarget(values) }
        } else {
            quantizeIfNeeded()
            sendRGB(latestRGB, force: false)
        }
    }

    private func quantizeIfNeeded() {
        guard !latestFloat.isEmpty else { return }
        if latestRGB.count != latestFloat.count { latestRGB = Array(repeating: 0, count: latestFloat.count) }
        for i in latestFloat.indices { latestRGB[i] = UInt8(clamping: Int(latestFloat[i].rounded())) }
    }

    private func sendInitialScreenFrameIfReady() {
        guard isRunning, !pausedForOverride, !hasQueuedInitialScreenFrame,
              connection?.state == .ready, !latestRGB.isEmpty || !latestFloat.isEmpty else { return }
        if smoothingConfig.enabled {
            smoothingEngine.reset()
            if latestFloat.isEmpty { smoothingEngine.setTarget(latestRGB) }
            else { smoothingEngine.setFloatingTarget(latestFloat) }
            guard smoothingEngine.step(now: ProcessInfo.processInfo.systemUptime, config: smoothingConfig,
                                       into: &smoothOutScratch).hasData else { return }
            sendRGB(smoothOutScratch, force: true)
        } else {
            quantizeIfNeeded()
            sendRGB(latestRGB, force: true)
        }
        hasQueuedInitialScreenFrame = true
    }

    public func submitFrame(rgbData: Data, width: Int, height: Int) {
        // 混合输出同样先采样再投递最新小尺寸 LED 帧，避免完整 RGB 图像在网络队列里积压。
        let (active, layout, lut) = paramLock.withLock { (snapshotActive, snapshotLayout, snapshotLUT) }
        guard active else { return }
        let sampled = WLEDDDPProtocol.sampleEdgeLEDs(rgbData: rgbData, width: width, height: height, layout: layout, lut: lut)
        guard !sampled.isEmpty else { return }
        let shouldDispatch = paramLock.withLock { () -> Bool in
            guard snapshotActive else { return false }
            pendingTime = DispatchTime.now().uptimeNanoseconds
            pendingFloat.removeAll()
            pendingRGB = sampled
            hasPendingRGB = true
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        if shouldDispatch { queue.async { [weak self] in self?.drainPendingFrame() } }
    }

    private func startTimer() {
        stopTimer()
        let hz = smoothingConfig.enabled ? max(15.0, min(90.0, smoothingConfig.updateFrequencyHz)) : 2.0
        let interval = DispatchTimeInterval.microseconds(Int((1_000_000.0 / hz).rounded()))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let tick = UInt64((1_000_000 / hz).rounded()) * 1000
        let start = clock.nextTick(DispatchTime.now().uptimeNanoseconds, interval: tick)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: start), repeating: interval, leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, !self.pausedForOverride else { return }
            if !self.hasQueuedInitialScreenFrame {
                self.sendInitialScreenFrameIfReady()
                return
            }
            if !self.smoothingConfig.enabled {
                self.sendRGB(self.latestRGB, force: false, idleTick: true)
                return
            }
            let (hasData, didChange) = self.smoothingEngine.step(
                now: ProcessInfo.processInfo.systemUptime,
                config: self.smoothingConfig,
                into: &self.smoothOutScratch
            )
            guard hasData else { return }
            if didChange {
                self.sendRGB(self.smoothOutScratch, force: true)
            } else {
                // 已收敛：仅在达到保活间隔时发包
                self.sendRGB(self.smoothOutScratch, force: false, idleTick: true)
            }
        }
        outputTimer = timer
        timer.resume()
    }

    private func stopTimer() {
        outputTimer?.cancel()
        outputTimer = nil
    }

    func sentFrameEvidence() -> DDPFirstFrameEvidence? {
        paramLock.withLock { startupEvidence }
    }

    private func recordCompletedFrame(connection conn: NWConnection, stamp: UInt64, revision: UInt64) {
        guard revision == epoch else { return }
        // Local UDP completion is not a remote acknowledgement. It gates the subsequent HTTP check.
        if isRunning && !pausedForOverride {
            paramLock.withLock {
                if countFrames { delivery.sent += 1 }
                if let probe = latencyProbe {
                    probe.record(stamp: stamp, now: DispatchTime.now().uptimeNanoseconds)
                }
                if startupEvidence == nil {
                    var localIP: String?
                    if case let .hostPort(host, _)? = conn.currentPath?.localEndpoint {
                        // WLED reports the IPv4 sender in info.lip when available.
                        if case let .ipv4(address) = host {
                            let ip = address.rawValue.map { String($0) }.joined(separator: ".")
                            if ip != "0.0.0.0" { localIP = ip }
                        }
                    }
                    startupEvidence = DDPFirstFrameEvidence(localSourceIP: localIP)
                }
            }
        }
        onFrameSent?()
    }

    private func sendRGB(_ rgbBytes: [UInt8], force: Bool, idleTick: Bool = false) {
        guard let conn = connection, conn.state == .ready, !rgbBytes.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force {
            guard frameGate.shouldSend(rgbBytes, now: now) else {
                paramLock.withLock {
                    if idleTick { delivery.idleTicks += 1 }
                    else { delivery.unchanged += 1 }
                }
                return
            }
        } else {
            _ = frameGate.shouldSend(rgbBytes, now: now)
        }

        let seq: UInt8 = sequence
        sequence = (sequence &+ 1) & 0x0F
        if sequence == 0 { sequence = 1 }

        let stamp = pausedForOverride ? 0 : latestTime, revision = epoch
        let total = rgbBytes.count
        if route.spans.isEmpty && total <= WLEDDDPProtocol.maxPayloadBytes {
            // 常见 <= 480 颗灯珠：单包原地覆写复用 `packetScratch`，零堆分配
            WLEDDDPProtocol.writePacket(
                rgbBytes: rgbBytes,
                offset: 0,
                length: total,
                sequence: seq,
                isLast: true,
                rgbw: route.channels == 4, baseOffset: route.offset,
                into: &packetScratch
            )
            conn.send(content: packetScratch, completion: .contentProcessed { [weak self, weak conn] error in
                guard let self, let conn, conn === self.connection else { return }
                if let error { self.recoverUDP(reason: error.wglowMessage) }
                else { self.recordCompletedFrame(connection: conn, stamp: stamp, revision: revision) }
            })
            return
        }

        let packets = route.packets(rgbBytes, sequence: seq)
        for (idx, packet) in packets.enumerated() {
            let isLast = idx == packets.count - 1
            conn.send(content: packet, completion: .contentProcessed { [weak self, weak conn] error in
                guard let self, let conn, conn === self.connection else { return }
                if let error { self.recoverUDP(reason: error.wglowMessage) }
                else if isLast { self.recordCompletedFrame(connection: conn, stamp: stamp, revision: revision) }
            })
        }
    }
}

