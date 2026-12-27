import SwiftUI
import HyperionCore

struct DiagnosticsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var metrics: DiagnosticsModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let message = controller.displayWaitMessage ?? controller.globalError {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if !controller.isCapturing {
                    Text(controller.captureRequested ? "正在启动同步…" : "开始同步后可查看帧率和黑边检测结果。")
                        .foregroundStyle(.secondary)
                }

                ForEach(controller.config.instances) { item in
                    deviceSection(item)
                }
                Section {
                    DisclosureGroup("性能检测") {
                        HStack {
                            Text(checkStatus).foregroundStyle(.secondary)
                            Spacer()
                            if metrics.isTesting {
                                Button("取消检测") { controller.cancelPerformanceCheck() }
                            } else {
                                Button(metrics.results.isEmpty ? "开始检测" : "重新检测") {
                                    controller.startPerformanceCheck()
                                }
                                .disabled(!controller.canTestPerformance)
                            }
                        }
                        if metrics.isTesting {
                            ProgressView(value: Double(DiagnosticsModel.testDuration - metrics.remaining),
                                         total: Double(DiagnosticsModel.testDuration))
                                .accessibilityLabel("检测进度")
                        }
                        ForEach(controller.config.instances) { item in
                            if let result = metrics.results[item.id] {
                                resultRows(item, result)
                            }
                        }
                        Text("仅检测正在同步的设备。WLED 延迟从采集回调算到本机发送完成，不含网络和灯带响应时间。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .monospacedDigit()
            Divider()
            HStack {
                Text("导出不含画面、设备名称和网络地址。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("导出诊断…", systemImage: "square.and.arrow.up") { controller.exportDiagnostics() }
                    .disabled(metrics.isTesting)
                    .fixedSize()
            }
            .padding()
        }
    }

    private var checkStatus: String {
        if metrics.isTesting { return "检测中，剩余 \(metrics.remaining) 秒" }
        if !metrics.results.isEmpty { return "检测完成" }
        return controller.canTestPerformance ? "检测时长 \(DiagnosticsModel.testDuration) 秒" : "请先开始或恢复同步"
    }

    private func deviceSection(_ item: LEDInstanceConfig) -> some View {
        let state = controller.state(for: item.id)
        let active = item.isEnabled && controller.isCapturing
        let status = !item.isEnabled ? "已停用" : (state.stage.isEmpty ? "待机" : state.stage)
        return Section(item.name) {
            LabeledContent("状态", value: status)
            if let error = state.lastError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
            }
            if item.backendKind == .wled && active {
                LabeledContent("信号源", value: controller.activeSource(for: item.id).rawValue)
                LabeledContent("WebSocket", value: state.socketConnected ? "已连接" : "未连接")
            }
            if active, let data = metrics.outputs[item.id] {
                if let display = controller.captureDisplay(for: item.id) {
                    let screen = display.isMain ? "主显示器" : "显示器 #\(display.id)"
                    LabeledContent("画面", value: "\(screen) · \(data.resolution)")
                } else {
                    LabeledContent("画面", value: data.resolution)
                }
                LabeledContent("采集 / 发送", value: String(format: "%.1f / %.1f fps", data.captureFPS, data.sentFPS))
                LabeledContent("累计丢帧", value: "\(data.droppedFrames)")
                LabeledContent("黑边", value: data.detectedBorder.isZero ? "无" : data.detectedBorder.description)
            }
        }
    }

    @ViewBuilder
    private func resultRows(_ item: LEDInstanceConfig, _ result: PerformanceResult) -> some View {
        if controller.config.instances.count > 1 {
            Text(item.name).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
        }
        LabeledContent("平均采集 / 发送", value: String(format: "%.1f / %.1f fps", result.captureFPS, result.sentFPS))
        LabeledContent("输出丢帧率", value: result.dropPercent.map { String(format: "%.2f%%", $0) } ?? "无样本")
            .help("检测期间丢帧数占已发送和丢弃总帧数的比例，不代表网络丢包率。")
        if item.backendKind == .wled {
            if let latency = result.latency {
                LabeledContent("本机发送延迟", value: String(format: "中位 %.2f ms · P95 %.2f ms", latency.median, latency.p95))
                    .help("共 \(latency.count) 个样本，95% 的样本不超过 P95。")
            } else {
                LabeledContent("本机发送延迟", value: "无新帧样本")
            }
        }
    }
}
