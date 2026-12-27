import SwiftUI
import HyperionCore

struct DiagnosticsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var metrics: DiagnosticsModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("屏幕采集", value: controller.isCapturing
                        ? String(format: "%d 路 · %.0f fps", controller.activeStreamCount, controller.latestCaptureFPS)
                        : (controller.captureRequested ? "启动中" : "待机"))
                    if let error = controller.displayWaitMessage ?? controller.globalError {
                        Text(error).foregroundStyle(.orange)
                    } else if !controller.isCapturing {
                        Text("开始同步后显示实时数据。").foregroundStyle(.secondary)
                    }
                }
                ForEach(controller.config.instances) { item in
                    let state = controller.state(for: item.id)
                    Section(item.name) {
                        LabeledContent("连接状态", value: !item.isEnabled ? "已停用" :
                            (state.stage.isEmpty ? "待机" : state.stage))
                        if let error = state.lastError {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    }
                        if item.backendKind == .wled {
                            LabeledContent("信号源", value: controller.activeSource(for: item.id).rawValue)
                            LabeledContent("WebSocket", value: state.socketConnected ? "已连接" : "未连接")
                        }
                        if let data = metrics.outputs[item.id], item.isEnabled, controller.isCapturing {
                            LabeledContent("画面", value: data.resolution)
                            LabeledContent("发送", value: String(format: "%.0f fps · 累计丢帧 %d", data.sentFPS, data.droppedFrames))
                            LabeledContent("检测到的黑边", value: data.detectedBorder.isZero ? "无" : data.detectedBorder.description)
                            if let median = data.latencyMedianMs, let p95 = data.latencyP95Ms {
                                LabeledContent("本机发送延迟",
                                               value: String(format: "中位 %.1f ms · P95 %.1f ms", median, p95))
                                    .help("从采集回调到本机发送完成，不含网络和灯带响应时间。")
                                LabeledContent("发送抖动（P95 − 中位数）",
                                               value: String(format: "%.2f ms", data.latencyHistory.last ?? 0))
                                JitterChart(values: data.latencyHistory)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .monospacedDigit()
            Divider()
            HStack {
                Text("导出时排除画面、设备名称和网络地址。").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("导出脱敏诊断…", systemImage: "square.and.arrow.up") { controller.exportDiagnostics() }
                    .disabled(controller.isCapturing && metrics.outputs.isEmpty)
            }
            .padding()
        }
    }
}

final class EffectsSelection: ObservableObject {
    @Published var id: UUID?
}

@MainActor
extension AppController {
    func manualSelection(for device: LEDInstanceConfig) -> WLEDSelection? {
        let runtime = state(for: device.id)
        guard device.backendKind == .wled, locatingInstanceID != device.id,
              !runtime.needsWLEDLiveTakeover, runtime.lastError == nil,
              runtime.isPausedForOverride || (!isCapturing && !captureRequested),
              let info = runtime.wledInfo else { return nil }
        return WLEDSelection(info: info, config: device.wled)
    }
}

struct EffectsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var selection: EffectsSelection

    var body: some View {
        let devices = controller.config.instances.filter { $0.backendKind == .wled }
        Form {
            if let device = devices.first(where: { $0.id == selection.id }) ?? devices.first {
                let state = controller.state(for: device.id)
                Section {
                    HStack {
                        if devices.count > 1 {
                            Picker("灯带", selection: Binding(get: { device.id }, set: { selection.id = $0 })) {
                                ForEach(devices) { item in Text(item.name).tag(item.id) }
                            }
                            .lineLimit(1)
                            .help(device.name)
                        } else {
                            Text(device.name).font(.headline).lineLimit(1).truncationMode(.middle).help(device.name)
                        }
                        Spacer()
                        if controller.canResumeSync(for: device.id) {
                            Button("恢复同步", systemImage: "display") {
                                Task { await controller.resumeLiveStream(id: device.id) }
                            }.fixedSize()
                        }
                        DeviceRefreshButton(controller: controller, id: device.id)
                            .id(device.id).fixedSize()
                    }
                    if let error = state.lastError { Text(error).foregroundStyle(.red) }
                }
                if let info = state.wledInfo, !info.effects.isEmpty {
                    WLEDEffectSection(info: info, selectedEffect: controller.manualSelection(for: device)?.effect) { effect in
                        Task { await controller.triggerWLEDEffect(id: device.id, effectID: effect) }
                    }
                    .id(device.id)
                } else {
                    Text("暂无可用特效，请检查连接后刷新。").foregroundStyle(.secondary)
                        .task(id: device.id) { await controller.refreshDeviceInfo(for: device.id) }
                }
            } else {
                Text("请先添加 WLED 灯带。")
            }
        }
        .formStyle(.grouped)
    }
}

/// Keep drag updates local. Commit once on release and coalesce keyboard edits.
struct HardwareBrightness: View {
    let controller: AppController
    let device: LEDInstanceConfig
    let brightness: Int
    var showTitle = false

    private final class Draft: ObservableObject {
        @Published var value: Int?
        var editing = false
        var pending: Task<Void, Never>?
    }
    @StateObject private var draft = Draft()

    var body: some View {
        let value = draft.value ?? max(1, brightness)
        let percent = max(1, Int((Double(value) * 100 / 255).rounded()))
        HStack(spacing: 8) {
            if showTitle { Text("硬件亮度") }
            else { Image(systemName: "sun.max").foregroundStyle(.secondary) }
            Slider(value: Binding(get: { Double(value) }, set: {
                draft.value = Int($0.rounded())
                if !draft.editing { commit(delay: true) }
            }), in: 1...255, onEditingChanged: { editing in
                draft.editing = editing
                if editing { draft.pending?.cancel() } else { commit(delay: false) }
            })
            .accessibilityLabel("\(device.name)硬件亮度")
            .accessibilityValue("\(percent)%")
            Text("\(percent)%")
                .font(.callout.monospacedDigit()).frame(width: 42, alignment: .trailing)
        }
        .help("调节整条灯带的硬件亮度")
    }

    private func commit(delay: Bool) {
        guard let value = draft.value else { return }
        draft.pending?.cancel()
        draft.pending = Task { @MainActor in
            if delay { try? await Task.sleep(nanoseconds: 200_000_000) }
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { draft.value = nil } }
            guard let current = controller.config.instances.first(where: { $0.id == device.id }),
                  current.backendKind == .wled, current.wled == device.wled else { return }
            await controller.setWLEDBrightness(id: device.id, brightness: value)
        }
    }
}
