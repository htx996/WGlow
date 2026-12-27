import SwiftUI
import AppKit
import HyperionCore

struct MenuBarView: View {
    @ObservedObject var controller: AppController
    var onOpenApp: () -> Void = {}
    var onQuit: () -> Void = { NSApp.terminate(nil) }

    var onSizeChange: () -> Void = {}

    var body: some View {
        Group {
            if controller.config.instances.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("欢迎使用 WGlow").font(.headline)
                    Text("先连接灯带，或导入已有的配置。").foregroundStyle(.secondary)
                    HStack {
                        Button("退出", action: onQuit)
                        Spacer()
                        Button("开始设置…", action: onOpenApp).buttonStyle(.borderedProminent)
                    }
                }
            } else {
                ViewThatFits(in: .vertical) {
                    panel(scrollDevices: false)
                    panel(scrollDevices: true)
                    ScrollView { panel(scrollDevices: false) }
                }
            }
        }
        .onChange(of: controller.config.instances.isEmpty) { _, _ in onSizeChange() }
        .padding(14)
        .frame(maxWidth: .infinity)
    }

    private func panel(scrollDevices: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            Divider()
            if scrollDevices {
                ScrollView { devices }
                    .frame(minHeight: 82, idealHeight: 82, maxHeight: .infinity)
            } else {
                devices
            }
            Divider()
            quickColorSection
            Divider()
            footerSection
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !controller.hasPermission { permissionBanner }
            if let message = controller.globalError, !message.isEmpty,
               controller.hasPermission || message != ScreenCaptureError.permissionDenied.localizedDescription {
                errorBanner(message)
            }
            if let message = controller.displayWaitMessage {
                Label(message, systemImage: "display")
                    .font(.callout)
            }
            if controller.isWaitingForResume {
                Label("解锁并操作键盘或鼠标后恢复", systemImage: "pause.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            instancesSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in onSizeChange() }
    }

    private var statusText: String {
        if controller.isWaitingForResume { return "已暂停" }
        if controller.displayWaitMessage != nil { return "等待显示器" }
        if controller.isCapturing { return hasOverrideActive ? "手动控制中" : "同步中" }
        if controller.captureRequested { return "启动中" }
        return "待机"
    }

    private var headerSection: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(overallStatusColor)
                    .frame(width: 8, height: 8)
                Text("WGlow")
                    .font(.headline)
                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: { controller.toggleCapture() }) {
                Label(
                    (controller.captureRequested || controller.isWaitingForResume) ? "停止" : "开始",
                    systemImage: (controller.captureRequested || controller.isWaitingForResume) ? "stop.fill" : "play.fill"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint((controller.captureRequested || controller.isWaitingForResume) ? .red : .accentColor)
        }
    }

    private var permissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("需要屏幕录制权限")
                    .font(.caption.weight(.semibold))
                Text("允许录制屏幕后即可同步灯光")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("授权") {
                controller.requestPermissionAndOpenSettings()
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private func errorBanner(_ text: String) -> some View {
        Label {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private var instancesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(controller.config.instances) { inst in
                let st = controller.state(for: inst.id)
                instanceRow(inst: inst, state: st)
            }
        }
    }

    private func instanceRow(inst: LEDInstanceConfig, state: InstanceRuntimeState) -> some View {
        let instID = inst.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Toggle("启用 \(inst.name)", isOn: Binding(
                    get: { controller.config.instances.first(where: { $0.id == instID })?.isEnabled ?? false },
                    set: { val in controller.setInstanceEnabled(id: instID, enabled: val) }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)

                Circle()
                    .fill(instanceStatusColor(inst: inst, state: state))
                    .frame(width: 7, height: 7)

                Text(inst.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                Spacer()

                if inst.backendKind == .wled, let info = state.wledInfo {
                    Button {
                        Task { await controller.setWLEDPower(id: inst.id, on: !info.isOn) }
                    } label: {
                        Image(systemName: "power")
                            .foregroundStyle(info.isOn ? .green : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(info.isOn ? "关闭 WLED" : "打开 WLED")
                    .help(info.isOn ? "关闭 WLED" : "打开 WLED")
                }

                Button {
                    controller.openWebUI(for: inst.id)
                } label: {
                    Image(systemName: "globe")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("打开设备管理页")
                .help("打开设备管理页")
            }

            if state.isPausedForOverride {
                Text("屏幕同步已暂停")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !state.stage.isEmpty && inst.isEnabled {
                Text(state.stage + (state.socketConnected ? " · WebSocket" : ""))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if inst.capture.blackBorder.enabled && controller.isCapturing && inst.isEnabled && !state.detectedBorder.isZero {
                Text("黑边: \(state.detectedBorder.description)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if inst.backendKind == .wled, let info = state.wledInfo, inst.wled.segmentID == nil, inst.wled.segments?.isEmpty != false, info.ledCount > 0, info.ledCount != inst.wled.layout.outputLEDCount {
                Text("灯珠数不匹配：设备 \(info.ledCount) / 输出 \(inst.wled.layout.outputLEDCount)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if let err = state.lastError, !err.isEmpty, err != controller.globalError {
                Label {
                    Text(err).font(.callout).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
            }
            if inst.isEnabled && inst.backendKind == .wled && state.needsWLEDLiveTakeover {
                Text("请先停止其他实时控制器，再清除旧实时模式。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button {
                    Task { await controller.takeOverWLEDAndStart(id: inst.id) }
                } label: {
                    Label("接管并启动", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private struct QuickEffect: Identifiable {
        let id: Int
        let title: String
        let icon: String
        let color: Color
    }

    private static let quickEffects: [QuickEffect] = [
        QuickEffect(id: 9, title: "彩虹", icon: "rainbow", color: .purple),
        QuickEffect(id: 38, title: "极光", icon: "wind", color: .mint),
        QuickEffect(id: 66, title: "火焰", icon: "flame.fill", color: .orange),
        QuickEffect(id: 101, title: "海浪", icon: "water.waves", color: .blue),
        QuickEffect(id: 76, title: "流星", icon: "sparkles", color: .indigo),
        QuickEffect(id: 2, title: "呼吸", icon: "waveform.path.ecg", color: .pink)
    ]

    private var hasOverrideActive: Bool {
        controller.config.instances.contains { inst in
            inst.isEnabled && controller.state(for: inst.id).isPausedForOverride
        }
    }

    private var hasEnabledWLED: Bool {
        controller.config.instances.contains { $0.isEnabled && $0.backendKind == .wled }
    }

    private var quickColorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 纯色快捷条
            HStack(spacing: 8) {
                Text("快捷纯色")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 8) {
                    colorDot(.warmWhite, rgb: (255, 190, 110), label: "暖白")
                    colorDot(.red, rgb: (255, 40, 40), label: "红色")
                    colorDot(.green, rgb: (40, 255, 80), label: "绿色")
                    colorDot(.blue, rgb: (40, 120, 255), label: "蓝色")
                    colorDot(.purple, rgb: (180, 50, 255), label: "紫色")
                    colorDot(.black, rgb: (0, 0, 0), label: "纯黑 / 熄灭")
                }
            }

            Divider()
                .opacity(0.45)

            // 快捷特效网格（2 行 × 3 列，对应 WLED 标准特效 ID）
            VStack(alignment: .leading, spacing: 6) {
                Text("快捷特效")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(Self.quickEffects) { effect in
                        effectTile(effect)
                    }
                }
            }

            // 底部操作：恢复流光溢彩 / 刷新设备
            HStack(spacing: 8) {
                let resume = Button {
                    Task {
                        for inst in controller.config.instances where inst.isEnabled {
                            await controller.resumeLiveStream(id: inst.id)
                        }
                    }
                } label: {
                    Label("恢复流光溢彩", systemImage: "tv.and.mediabox")
                        .frame(maxWidth: .infinity)
                }
                if hasOverrideActive {
                    resume.buttonStyle(.borderedProminent)
                } else {
                    resume.buttonStyle(.bordered)
                }

                Button {
                    Task {
                        for inst in controller.config.instances {
                            await controller.refreshDeviceInfo(for: inst.id)
                        }
                    }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .help("刷新所有设备状态")
            }
        }
    }

    private func effectTile(_ effect: QuickEffect) -> some View {
        let isActive = controller.config.instances.contains { inst in
            let st = controller.state(for: inst.id)
            return inst.isEnabled && inst.backendKind == .wled
                && st.isPausedForOverride
                && st.wledInfo?.currentEffectID == effect.id
        }
        return Button {
            Task {
                for inst in controller.config.instances where inst.isEnabled && inst.backendKind == .wled {
                    await controller.triggerWLEDEffect(id: inst.id, effectID: effect.id)
                }
            }
        } label: {
            Label {
                Text(effect.title).lineLimit(1)
            } icon: {
                Image(systemName: isActive ? "checkmark" : effect.icon)
                    .foregroundStyle(isActive ? Color.accentColor : effect.color)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .disabled(!hasEnabledWLED)
        .help("切换 WLED 特效：\(effect.title)")
    }

    private func colorDot(_ color: Color, rgb: (Int, Int, Int), label: String) -> some View {
        return Button {
            Task {
                for inst in controller.config.instances where inst.isEnabled {
                    await controller.setSolidColor(id: inst.id, r: rgb.0, g: rgb.1, b: rgb.2)
                }
            }
        } label: {
            Image(systemName: "circle.fill")
                .font(.title2)
                .foregroundStyle(color)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .help(label)
    }

    private var footerSection: some View {
        HStack {
            Toggle("开机自启", isOn: Binding(
                get: { controller.launchAtLogin },
                set: { controller.applyLaunchAtLogin($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!LaunchAtLoginManager.isBundledApp)

            Spacer()

            Button("设置…") {
                onOpenApp()
            }
            .controlSize(.small)

            Button("退出") {
                onQuit()
            }
            .controlSize(.small)
        }
    }

    private var overallStatusColor: Color {
        guard controller.isCapturing else { return .secondary }
        let enabled = controller.config.instances.filter(\.isEnabled)
        if enabled.isEmpty { return .secondary }
        let allConnected = enabled.allSatisfy { controller.state(for: $0.id).status.isConnected }
        return allConnected ? .green : .orange
    }

    private func instanceStatusColor(inst: LEDInstanceConfig, state: InstanceRuntimeState) -> Color {
        guard inst.isEnabled, controller.isCapturing else { return .secondary }
        if state.isPausedForOverride { return .orange }
        return state.status.isConnected ? .green : .orange
    }
}

private extension Color {
    static let warmWhite = Color(red: 1.0, green: 0.78, blue: 0.48)
}

