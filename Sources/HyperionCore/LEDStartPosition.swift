import Foundation

extension WLEDDDPProtocol.Edge {
    public var name: String {
        switch self {
        case .top: return "上边"
        case .right: return "右边"
        case .bottom: return "下边"
        case .left: return "左边"
        }
    }

    public var countingOrigin: String {
        self == .top || self == .bottom ? "从左数" : "从上数"
    }
}

extension WLEDDDPProtocol.LEDPosition {
    /// Screen coordinates are independent of the electrical wiring direction.
    public var screenDescription: String {
        "\(edge.name)\(edge.countingOrigin)第 \(indexInEdge + 1) 颗"
    }
}

extension WLEDLayoutConfig {
    /// Resolve through the same ordering used by the preview and LED output.
    /// This is a presentation of the existing profile, not a stored second start.
    public var screenStart: WLEDDDPProtocol.LEDPosition? {
        WLEDDDPProtocol.orderedLEDPositions(layout: self).first
    }

    public func count(on edge: WLEDDDPProtocol.Edge) -> Int {
        switch edge {
        case .top: return topCount
        case .bottom: return bottomCount
        case .left: return leftCount
        case .right: return rightCount
        }
    }

    public mutating func setScreenStart(on edge: WLEDDDPProtocol.Edge, number: Int) {
        let count = count(on: edge)
        guard count > 0 else { return }
        let index = min(count, max(1, number)) - 1
        if let match = WLEDDDPProtocol.orderedLEDPositions(layout: self).first(where: {
            $0.edge == edge && $0.indexInEdge == index
        }) {
            startOffset = match.baseIndex
        }
    }

    public mutating func setDirection(clockwise newValue: Bool) {
        guard newValue != clockwise else { return }
        let start = screenStart
        clockwise = newValue
        if let start { setScreenStart(on: start.edge, number: start.indexInEdge + 1) }
    }

    public mutating func setCount(_ number: Int, on edge: WLEDDDPProtocol.Edge,
                                  preserving anchor: WLEDDDPProtocol.LEDPosition? = nil) {
        let start = anchor ?? screenStart
        let value = min(4096, max(0, number))
        switch edge {
        case .top: topCount = value
        case .right: rightCount = value
        case .bottom: bottomCount = value
        case .left: leftCount = value
        }
        guard let start else {
            startOffset = 0
            return
        }
        guard count(on: start.edge) > 0 else {
            // The first slot of the removed edge now belongs to the next nonempty edge.
            let reversed = clockwise == (start.edge == .bottom || start.edge == .left)
            let distance = reversed ? start.edgeCount - 1 - start.indexInEdge : start.indexInEdge
            startOffset = start.baseIndex - distance
            startOffset = normalizedStartOffset
            return
        }
        setScreenStart(on: start.edge, number: start.indexInEdge + 1)
    }
}
