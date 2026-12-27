import Combine
import Foundation
import Testing
@testable import HyperionCore

@Suite("Settings and diagnostics")
struct DiagnosticsPresentationTests {
    @MainActor @Test func diagnosticsNeverInvalidateSettings() {
        let controller = AppController(config: AppConfig(), recoveryStore: nil)
        let model = controller.diagnostics
        var generalUpdates = 0
        var diagnosticUpdates = 0
        let general = controller.objectWillChange.sink { generalUpdates += 1 }
        let stats = model.objectWillChange.sink { diagnosticUpdates += 1 }
        defer { general.cancel(); stats.cancel() }

        let id = UUID()
        let sample = [id: OutputMetrics()]
        model.publish(sample)
        #expect(model.outputs.isEmpty)
        #expect(diagnosticUpdates == 0)
        model.isVisible = true
        model.publish(sample)
        #expect(model.outputs == sample)
        #expect(diagnosticUpdates == 1)
        model.isVisible = false
        #expect(model.outputs.isEmpty)
        model.publish(sample)
        #expect(diagnosticUpdates == 2)
        #expect(generalUpdates == 0)
    }

    @Test func sampleWindowExcludesOldRepeatedAndLateFrames() throws {
        let probe = LatencyProbe(start: 1_000_000, deadline: 20_000_000)
        probe.record(stamp: 990_000, now: 2_000_000)
        probe.record(stamp: 1_000_000, now: 3_000_000)
        probe.record(stamp: 1_000_000, now: 5_000_000)
        probe.record(stamp: 3_000_000, now: 2_999_999)
        probe.record(stamp: 4_000_000, now: 20_000_000)
        probe.record(stamp: 5_000_000, now: 20_000_001)
        #expect(probe.samples == [2, 16])
        let summary = try #require(LatencySummary(probe.samples))
        #expect(summary.median == 9 && summary.p95 == 16)
        #expect(LatencySummary([]) == nil)
    }

    @Test func summaryCoversTheWholeTestRatherThanARollingWindow() throws {
        let data = (1...250).reversed().map(Double.init)
        let result = try #require(LatencySummary(data))
        #expect(result.count == 250)
        #expect(result.median == 125.5)
        #expect(result.p95 == 238)
    }

    @Test func hiddenCountersSkipMetadataAndPreserveOnlyDrops() {
        let a = UUID(), b = UUID()
        let counters = FrameCounters()
        var reads = 0
        func size() -> String { reads += 1; return "320×180" }
        counters.capture([a,b], border: .zero, resolution: size())
        counters.sent(a)
        #expect(reads == 0 && counters.snapshot().isEmpty)
        counters.reset(collecting: true)
        counters.capture([a,b], border: .zero, resolution: size())
        counters.sent(a)
        counters.dropped(b)
        let visible = counters.snapshot()
        #expect(reads == 1)
        #expect(visible[a]?.captured == 1 && visible[b]?.captured == 1)
        #expect(visible[a]?.sent == 1 && visible[b]?.sent == 0)
        counters.reset(collecting: false)
        counters.capture([a,b], border: .zero, resolution: size())
        counters.sent(a)
        #expect(reads == 1 && counters.snapshot()[a]?.sent == 0)
        #expect(counters.snapshot()[b]?.dropped == 1)
        counters.reset(collecting: false, clearDrops: true)
        #expect(counters.snapshot().isEmpty)
    }

    @Test func ratesArePerDeviceAndUseActualElapsedTime() throws {
        let first = FrameTotals(captured: 855, sent: 300, dropped: 35)
        let last = FrameTotals(captured: 1110, sent: 498, dropped: 37)
        let result = PerformanceResult(from: first, to: last, seconds: 10.2, latency: nil)
        #expect(abs(result.captureFPS - 25) < 0.001)
        #expect(abs(result.sentFPS - 198/10.2) < 0.001)
        #expect(result.dropPercent == 1 && result.drops == 2)
        #expect(result.report.contains("drop_pct=1.00"))
        #expect(result.report.contains("samples=0") && !result.report.contains("p95ms"))
        let empty = PerformanceResult(from: first, to: first, seconds: 0, latency: nil)
        #expect(empty.dropPercent == nil && empty.sentFPS == 0)
        #expect(!empty.report.contains("drop_pct="))
    }

    @MainActor @Test func idleTestRejectedAndExportRemainsRedacted() {
        let controller = AppController(config: AppConfig(), recoveryStore: nil)
        let id = controller.config.instances[0].id
        let model = controller.diagnostics
        model.isVisible = true
        controller.startPerformanceCheck()
        #expect(!model.isTesting)
        model.results = [id: PerformanceResult(from: .init(), to: .init(sent: 200),
                                               seconds: 10, latency: LatencySummary([1,2,3]))]
        let report = controller.diagnosticReport()
        #expect(report.contains("p95ms=3.000"))
        #expect(!report.contains(controller.config.instances[0].wled.host))
        #expect(!report.contains(id.uuidString))
        model.isVisible = false
        #expect(model.results.isEmpty && model.outputs.isEmpty)
        #expect(!controller.diagnosticReport().contains("p95ms"))
    }

    @Test func screenLabelFollowsActualFallbackWithoutRewritingProfile() {
        var config = AppConfig()
        let id = config.instances[0].id
        config.instances[0].capture.displayID = 10
        let display = DisplayInfo(id: 1, width: 2560, height: 1440, isMain: true)
        #expect(config.effectiveDisplay(for: id, in: [display]) == display)
        #expect(config.instances[0].capture.displayID == 10)
        var second = LEDInstanceConfig()
        second.capture.displayID = 11
        config.instances.append(second)
        #expect(config.effectiveDisplay(for: id, in: [display]) == nil)
        config.instances[1].isEnabled = false
        #expect(config.effectiveDisplay(for: id, in: [display]) == display)
        config.instances[0].capture.displayUUID = UUID()
        #expect(config.effectiveDisplay(for: id, in: [display]) == nil)
    }
}
