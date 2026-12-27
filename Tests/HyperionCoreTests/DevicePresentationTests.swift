import Foundation
import Testing
@testable import HyperionCore

@Suite("WLED device presentation")
struct DevicePresentationTests {
    private func sampleInfo() throws -> WLEDDeviceInfo {
        let segments: [[String: Any]] = [
            ["id": 0, "start": 0, "stop": 15, "fx": 9, "on": true],
            ["id": 3, "start": 15, "stop": 45, "fx": 0, "col": [[255, 190, 110, 0]]],
            ["id": 5, "start": 45, "stop": 60, "fx": 0, "col": [[255, 190, 110]]],
            ["id": 6, "start": 60, "stop": 90, "fx": 0, "on": false]
        ]
        let data = try JSONSerialization.data(withJSONObject: ["state": ["on": true, "seg": segments], "info": [:]])
        return try WLEDJSONClient.parseDeviceInfo(data: data)
    }

    @Test func shortcutsRequireConsistentTargetSegments() throws {
        var info = try sampleInfo()
        var config = WLEDServerConfig()
        #expect(WLEDSelection(info: info, config: config)?.effect == 9)
        config.segmentID = 3
        #expect(WLEDSelection(info: info, config: config)?.effect == 0)
        config.segments = [SegmentProfile(id: 3), SegmentProfile(id: 5)]
        let selection = try #require(WLEDSelection(info: info, config: config))
        #expect(selection.matchesColor(r: 255, g: 190, b: 110))
        #expect(!selection.matchesColor(r: 255, g: 190, b: 111))
        info.segments[2].color = [255, 190, 110, 1]
        #expect(WLEDSelection(info: info, config: config)?.matchesColor(r: 255, g: 190, b: 110) == false)
        for id in [0, 6, 8] {
            config.segments = [SegmentProfile(id: 3), SegmentProfile(id: id)]
            #expect(WLEDSelection(info: info, config: config) == nil)
        }
    }

    @Test func shortcutsMatchRGBWCommandAndRejectIncompleteData() throws {
        var info = try sampleInfo()
        var config = WLEDServerConfig()
        config.segmentID = 3
        config.rgbw = true
        config.whiteMix = 0.5
        config.whiteGain = 1.5
        #expect(config.solidChannels(r: 255, g: 190, b: 110) == [200, 135, 55, 83])
        info.segments[1].color = [200, 135, 55, 83]
        #expect(WLEDSelection(info: info, config: config)?.matchesColor(r: 255, g: 190, b: 110) == true)
        for bad in [[200, 135, 55], [200, 135], [], nil] {
            info.segments[1].color = bad
            #expect(WLEDSelection(info: info, config: config)?.matchesColor(r: 255, g: 190, b: 110) == false)
        }
    }

    @Test func inactiveOrStreamingDevicesHaveNoSelection() throws {
        var info = try sampleInfo()
        let config = WLEDServerConfig()
        info.isOn = false
        #expect(WLEDSelection(info: info, config: config) == nil)
        info.isOn = true
        info.isLiveActive = true
        #expect(WLEDSelection(info: info, config: config) == nil)
    }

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

    @Test func menuUsesEditedWLEDOrFirstEnabledFallback() {
        var config = AppConfig()
        let first = config.instances[0]
        let second = LEDInstanceConfig(name: "电视灯带")
        let server = LEDInstanceConfig(name: "服务器", backendKind: .hyperion)
        config.instances = [server, first, second]
        config.selectedInstanceID = second.id
        #expect(config.menuEffectsDeviceID == second.id)
        config.instances[2].isEnabled = false
        #expect(config.menuEffectsDeviceID == first.id)
        config.selectedInstanceID = server.id
        #expect(config.menuEffectsDeviceID == first.id)
        config.instances[1].isEnabled = false
        #expect(config.menuEffectsDeviceID == nil)
        #expect(AppConfig.unconfigured.menuEffectsDeviceID == nil)
    }

    @Test func effectPagesSkipReservedNumbersAndHandleMissingSelection() {
        let effects = (0..<80).filter { !(12...38).contains($0) }.map {
            WLEDEffectItem(id: $0, name: "示例 #\($0)")
        }
        #expect(effects.page(containingEffect: 66, pageSize: 24) == 1)
        #expect(effects.page(containingEffect: 79, pageSize: 24) == 2)
        #expect(effects.page(containingEffect: 19, pageSize: 24) == 0)
        #expect(effects.page(containingEffect: nil, pageSize: 24) == 0)
        #expect(effects.page(containingEffect: 66, pageSize: 0) == 0)
        #expect(effects.matchingEffects(" #6 ").map(\.id) == [6])
        #expect(effects.matchingEffects("#12").isEmpty)
    }

    @Test @MainActor func manualEntryDoesNotReportAScan() {
        let controller = AppController(config: .unconfigured, recoveryStore: nil)
        controller.presentAddWLEDSheet(autoScan: false)
        #expect(!controller.isScanningWLED)
        #expect(!controller.hasStartedWLEDScan)
        #expect(controller.isPresentingAddWLEDSheet)
        controller.dismissAddWLEDSheet()
        #expect(!controller.isPresentingAddWLEDSheet)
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
