import Foundation
import Testing
@testable import HyperionCore

@Suite("WLED device presentation")
struct DevicePresentationTests {
    @Test func physicalSummaryIncludesActualCounts() {
        var layout = WLEDLayoutConfig()
        layout.topCount = 35
        layout.bottomCount = 28
        layout.leftCount = 19
        layout.rightCount = 18
        layout.hardwareLEDCount = 120
        layout.blacklistStart = 100
        layout.blacklistCount = 20
        #expect(layout.mappingSummary == "实际映射 100 颗 · 屏蔽 20 颗 · 总输出 120 颗")
        layout.blacklistStart = 116
        layout.blacklistCount = 24
        #expect(layout.mappingSummary.contains("屏蔽 4 颗 · 未分配 16 颗"))
        layout.leadingBlacklistCount = 12
        layout.blacklistStart = 6
        #expect(layout.mappingSummary.contains("实际映射 90 颗 · 屏蔽 30 颗"))
        #expect(layout.mappingSummary.contains("10 个取色位置"))
    }

    @Test func filteringDoesNotRenumberEffectCommands() throws {
        var effects = (0..<223).map { "Example \($0)" }
        for id in 45...65 { effects[id] = "RSVD" }
        effects[222] = "Xmas Twinkle"
        let data = try JSONSerialization.data(withJSONObject: ["effects": effects, "state": [:], "info": [:]])
        let info = try WLEDJSONClient.parseDeviceInfo(data: data)
        #expect(info.effects.count == 202)
        #expect(info.effects[45].id == 66)
        #expect(info.effects.matchingEffects("rsvd").isEmpty)
        #expect(info.effects.matchingEffects("  xmas ").first?.id == 222)
        #expect(info.effects.matchingEffects("#222").first?.name == "Xmas Twinkle")
        #expect(info.effects.matchingEffects("").count == 202)
    }
}
