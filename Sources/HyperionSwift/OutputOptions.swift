import SwiftUI
import HyperionCore

struct OutputOptions: View {
    @ObservedObject var controller: AppController
    let id: UUID

    private var server: WLEDServerConfig? {
        controller.config.instances.first(where: { $0.id == id })?.wled
    }

    private func modify(_ edit: (inout WLEDServerConfig) -> Void) {
        guard let i = controller.config.instances.firstIndex(where: { $0.id == id }) else { return }
        var device = controller.config.instances[i].wled
        edit(&device)
        controller.config.instances[i].wled = device
    }

    private func rule(_ path: WritableKeyPath<SourcePolicy,Int>) -> Binding<Int> {
        Binding(get: { (server?.policy ?? SourcePolicy())[keyPath: path] }, set: { value in
            modify { device in
                var policy = device.policy ?? SourcePolicy()
                policy[keyPath: path] = value
                device.policy = policy
            }
        })
    }

    private func profile(_ item: SegmentProfile) -> Binding<SegmentProfile> {
        Binding(get: { server?.segments?.first(where: { $0.id == item.id }) ?? item }, set: { value in
            modify { device in
                guard let i = device.segments?.firstIndex(where: { $0.id == item.id }) else { return }
                device.segments?[i] = value
            }
        })
    }

    private var policies: some View {
        let p = server?.policy ?? SourcePolicy()
        return Section("信号源与自动恢复") {
            Text("数字越大优先级越高。同级依次为定位、手动、屏幕。系统暂停、外部实时源及关灯始终优先。")
                .font(.caption).foregroundStyle(.secondary)
            Stepper("屏幕同步   \(p.screen)", value: rule(\.screen), in: 1...255)
            Stepper("手动颜色与特效   \(p.manual)", value: rule(\.manual), in: 1...255)
            Stepper("灯珠定位   \(p.locator)", value: rule(\.locator), in: 1...255)
            Stepper("手动保持   \(timeout(p.manualSeconds))", value: rule(\.manualSeconds), in: 0...3600, step: 5)
            Stepper("外部控制结束后   \(timeout(p.externalSeconds))", value: rule(\.externalSeconds), in: 0...3600, step: 5)
            Text("自动恢复要求设备已开灯且没有其他实时源。外部覆盖仍在生效时继续等待。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func timeout(_ seconds: Int) -> String {
        seconds == 0 ? "手动恢复" : "\(seconds) 秒后恢复"
    }

    private var segmentControls: some View {
        let active = server?.segments ?? []
        let available = controller.state(for: id).wledInfo?.segments ?? []
        return Section("多分段映射") {
            Text("添加后取代单段输出。只向已选地址发送 DDP，电源与硬件亮度仍由整台设备共享。移除全部分段可回到单段模式。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(active) { item in
                SegmentEditor(profile: profile(item)) {
                    modify { $0.segments?.removeAll(where: { $0.id == item.id }) }
                }
            }
            if available.isEmpty {
                Button("读取可用分段") { Task { await controller.refreshDeviceInfo(for: id) } }
            } else {
                Menu("添加设备分段") {
                    ForEach(available) { seg in
                        Button("分段 \(seg.id) · \(seg.length) 颗") {
                            modify { device in
                                device.segmentID = nil
                                device.segments = (device.segments ?? []) + [SegmentProfile(id: seg.id)]
                            }
                        }.disabled(active.contains(where: { $0.id == seg.id }) || active.count >= 32)
                    }
                }
            }
        }
    }

    var body: some View {
        let rt = controller.state(for: id)
        Section("延迟校准") {
            if let jitter = rt.latencyHistory.last {
                LabeledContent("发送抖动 · P95 与中位数之差", value: String(format: "%.2f ms", jitter))
                JitterChart(values: rt.latencyHistory)
            }
            Button("估算并填写多设备延迟") { Task { await controller.calibrateNetwork() } }
                .disabled(controller.calibrating)
            Text(controller.calibrationReport.isEmpty
                 ? "按 7 次网络往返时间估算，覆盖已启用设备的发送延迟。实际发光时间可再手动微调。"
                 : controller.calibrationReport)
                .font(.caption).foregroundStyle(.secondary)
        }
        policies
        segmentControls
    }
}

private struct JitterChart: View {
    let values: [Double]
    var body: some View {
        Canvas { context, size in
            let ceiling = max(1, values.max() ?? 1)
            var path = Path()
            for (index,value) in values.enumerated() {
                let x = size.width * Double(60-values.count+index) / 59
                let point = CGPoint(x: x, y: (size.height-2)*(1-value/ceiling)+1)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(.accentColor), lineWidth: 2)
        }
        .frame(height: 48)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityLabel("最近 60 次发送抖动采样")
    }
}

private struct SegmentEditor: View {
    @Binding var profile: SegmentProfile
    let remove: () -> Void

    var body: some View {
        DisclosureGroup("分段 \(profile.id) · \(profile.region.rawValue)") {
            Picker("取色区域", selection: $profile.region) {
                ForEach(SegmentRegion.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Toggle("反向输出", isOn: $profile.reverse)
            adjustment("亮度", $profile.brightness)
            adjustment("Gamma", $profile.gamma, range: 0.5...3)
            adjustment("红", $profile.red)
            adjustment("绿", $profile.green)
            adjustment("蓝", $profile.blue)
            Button("移除此映射", role: .destructive, action: remove)
        }
    }

    private func adjustment(_ label: String, _ value: Binding<Double>, range: ClosedRange<Double> = 0...1) -> some View {
        HStack {
            Text(label).frame(width: 56, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: "%.2f", value.wrappedValue)).monospacedDigit()
        }
    }
}
