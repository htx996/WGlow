import Testing
@testable import HyperionCore

@Suite("LED start position")
struct LEDStartPositionTests {
    private var example: WLEDLayoutConfig {
        WLEDLayoutConfig(topCount: 35, rightCount: 18, bottomCount: 28, leftCount: 19,
                         startCorner: .bottomLeft, clockwise: true, startOffset: 81,
                         hardwareLEDCount: 120, blacklistStart: 100, blacklistCount: 20)
    }

    @Test func readsExistingProfileWithoutChangingOutput() {
        var layout = example
        #expect(layout.screenStart?.screenDescription == "下边从左数第 19 颗")
        layout.setScreenStart(on: .bottom, number: 19)
        #expect(layout == example)
        layout.setScreenStart(on: .bottom, number: 20)
        #expect(layout.startOffset == 80)
        #expect(WLEDDDPProtocol.activePhysicalIndices(layout: layout) == Array(0..<100))
    }

    @Test func positionsRoundTripAndReverseAroundSameLED() {
        for corner in WLEDStartCorner.allCases {
            for clockwise in [true, false] {
                var layout = WLEDLayoutConfig(topCount: 3, rightCount: 4, bottomCount: 5, leftCount: 2,
                                              startCorner: corner, clockwise: clockwise, startOffset: -3)
                for pos in WLEDDDPProtocol.orderedLEDPositions(layout: layout) {
                    layout.setScreenStart(on: pos.edge, number: pos.indexInEdge + 1)
                    #expect(layout.screenStart == pos)
                    let prior = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
                    layout.setDirection(clockwise: !clockwise)
                    let reversed = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
                    #expect(reversed.first?.screenDescription == pos.screenDescription)
                    #expect(reversed.dropFirst().map(\.screenDescription) == prior.dropFirst().reversed().map(\.screenDescription))
                    layout.setDirection(clockwise: clockwise)
                    #expect(layout.startOffset == pos.baseIndex)
                }
            }
        }
    }

    @Test func editsKeepAnchorAcrossIntermediateDigitsAndEmptyEdges() {
        var layout = example
        let start = layout.screenStart
        layout.setCount(2, on: .bottom, preserving: start)
        #expect(layout.screenStart?.indexInEdge == 1)
        layout.setCount(28, on: .bottom, preserving: start)
        #expect(layout == example)
        layout.setCount(50, on: .top)
        #expect(layout.screenStart?.screenDescription == "下边从左数第 19 颗")
        layout.setCount(0, on: .bottom)
        #expect(layout.screenStart?.screenDescription == "左边从上数第 19 颗")
        let saved = layout
        layout.setScreenStart(on: .bottom, number: 1)
        #expect(layout == saved)
        for edge in [WLEDDDPProtocol.Edge.left, .right, .top] { layout.setCount(0, on: edge) }
        #expect(layout.screenStart == nil)
        layout.setCount(1, on: .right)
        #expect(layout.screenStart?.screenDescription == "右边从上数第 1 颗")
    }

    @Test func removingStartEdgeAdvancesToNextPopulatedEdge() {
        for corner in WLEDStartCorner.allCases {
            for clockwise in [true, false] {
                for edge in [WLEDDDPProtocol.Edge.top, .right, .bottom, .left] {
                    var layout = WLEDLayoutConfig(topCount: 5, rightCount: 4, bottomCount: 3, leftCount: 6,
                                                  startCorner: corner, clockwise: clockwise)
                    layout.setScreenStart(on: edge, number: 2)
                    let before = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
                    let next = before.first { $0.edge != edge }
                    layout.setCount(0, on: edge)
                    #expect(layout.screenStart?.screenDescription == next?.screenDescription)
                }
            }
        }
    }

    @Test func locatorFlashesFirstUnmaskedLED() {
        var layout = example
        layout.leadingBlacklistCount = 3
        layout.setScreenStart(on: .left, number: 7)
        #expect(layout.screenStart?.screenDescription == "左边从上数第 7 颗")
        let pulse = WLEDDirectClient.buildEdgeLocatorPattern(layout: layout, pulseOn: true)
        #expect(Array(pulse.prefix(9)) == Array(repeating: UInt8(0), count: 9))
        #expect(Array(pulse[9..<12]) == [255, 255, 255])
    }
}
