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

    @Test func jitterUsesOnlyLastSixtyAvailableSamples() {
        var data = OutputMetrics()
        for i in 1...65 { data.recordLatency((median: 1, p95: Double(i) + 1)) }
        #expect(data.latencyHistory == (6...65).map(Double.init))
        data.recordLatency(nil)
        #expect(data.latencyHistory.count == 60)
        #expect(data.latencyP95Ms == nil)
        #expect(data.latencyMedianMs == nil)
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
