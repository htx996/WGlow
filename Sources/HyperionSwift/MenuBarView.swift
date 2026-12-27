import SwiftUI
import AppKit
import HyperionCore

struct MenuBarView: View {
    @ObservedObject var controller: AppController
    @Environment(\.windowMotion) private var motion
    var onOpenApp: () -> Void = {}
    var onEffects: (UUID) -> Void = { _ in }
    var onQuit: () -> Void = { NSApp.terminate(nil) }

    var onSizeChange: () -> Void = {}

    var body: some View {
        Group {
            if controller.config.instances.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("欢迎使用 WGlow").font(.headline)
                    Text("连接灯带或导入配置。").foregroundStyle(.secondary)
                    HStack {
                        Button("退出", action: onQuit)
                        Spacer()
                        Button("开始设置", action: onOpenApp).buttonStyle(.borderedProminent)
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
        .onChange(of: controller.config.instances.contains(where: \.isEnabled)) { _, _ in onSizeChange() }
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
            if controller.config.instances.contains(where: \.isEnabled) {
                quickColorSection
                Divider()
            }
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
        if !controller.config.instances.contains(where: \.isEnabled) { return "未启用设备" }
        if controller.isWaitingForResume { return "已暂停" }
        if controller.displayWaitMessage != nil { return "等待显示器" }
        if controller.isCapturing {
            let active = controller.config.instances.filter(\.isEnabled)
            if active.count == 1, let item = active.first {
                let state = controller.state(for: item.id)
                if controller.locatingInstanceID == item.id { return "灯珠定位" }
                if state.isPausedForOverride { return state.stage == "外部控制" ? "外部控制" : "已暂停" }
                if !state.stage.isEmpty { return state.stage }
            }
            return hasOverrideActive ? (active.allSatisfy { controller.state(for: $0.id).isPausedForOverride } ? "已暂停" : "部分暂停") : "同步中"
        }
        if controller.captureRequested { return "启动中" }
        return "待机"
    }

    private var headerSection: some View {
        let stopping = controller.captureRequested || controller.isWaitingForResume
        return HStack {
            HStack(spacing: 6) {
                Text("WGlow")
                    .font(.headline)
                Text(statusText)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .feedback(for: statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: { controller.toggleCapture() }) {
                Label(stopping ? "停止" : "开始", systemImage: stopping ? "stop.fill" : "play.fill")
                    .contentTransition(.opacity)
                    .feedback(for: stopping)
            }
            .buttonStyle(.borderedProminent)
            .tint(stopping ? .red : .accentColor)
            .disabled(!stopping && !controller.config.instances.contains(where: \.isEnabled))
            .help(stopping ? "停止屏幕同步" : "开始屏幕同步")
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
        .padding(.vertical, 4)
    }

    private func errorBanner(_ text: String) -> some View {
        Label {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var instancesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(controller.config.instances) { inst in
                if inst.id != controller.config.instances.first?.id { Divider() }
                instanceRow(inst: inst, state: controller.state(for: inst.id))
            }
        }
    }

    private func instanceRow(inst: LEDInstanceConfig, state: InstanceRuntimeState) -> some View {
        let instID = inst.id
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if controller.config.instances.count > 1 || !inst.isEnabled {
                    Toggle("启用 \(inst.name)", isOn: Binding(
                        get: { controller.config.instances.first(where: { $0.id == instID })?.isEnabled ?? false },
                        set: { val in controller.setInstanceEnabled(id: instID, enabled: val) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .help("让\(inst.name)参与同步")
                }
                if controller.config.instances.count > 1 {
                    Circle().fill(instanceStatusColor(inst: inst, state: state)).frame(width: 7, height: 7)
                }

                Text(inst.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(inst.name)

                Spacer()

                if state.lastError != nil || (inst.backendKind == .wled && state.wledInfo == nil) {
                    DeviceRefreshButton(controller: controller, id: instID)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                if inst.backendKind == .wled, let info = state.wledInfo {
                    DevicePowerSwitch(controller: controller, device: inst, isOn: info.isOn)
                        .labelsHidden()
                }
            }
            if controller.config.instances.count > 1 && inst.isEnabled && !state.stage.isEmpty && state.stage != "同步中" {
                Text(state.stage).font(.caption).foregroundStyle(.secondary)
            }
            if inst.backendKind == .wled, let info = state.wledInfo {
                HardwareBrightness(controller: controller, device: inst, brightness: info.brightness)
                    .controlSize(.small)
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
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .contextMenu {
            Button("刷新设备状态") { Task { await controller.refreshDeviceInfo(for: instID) } }
            Button("打开管理页") { controller.openWebUI(for: instID) }
            if inst.backendKind == .wled {
                Button("更多特效…") { onEffects(instID) }
            }
            Button(inst.isEnabled ? "停用设备" : "启用设备") {
                controller.setInstanceEnabled(id: instID, enabled: !inst.isEnabled)
            }
        }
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

    private var quickColorSection: some View {
        let enabled = controller.config.instances.filter(\.isEnabled)
        let wled = enabled.filter { $0.backendKind == .wled }
        let selections = wled.compactMap { controller.manualSelection(for: $0) }
        let confirmed = !selections.isEmpty && selections.count == wled.count
        let colors = confirmed && enabled.count == wled.count ? selections : []
        let firstEffect = selections.first?.effect
        let activeEffect = confirmed && selections.allSatisfy({ $0.effect == firstEffect }) ? firstEffect : nil

        return VStack(alignment: .leading, spacing: 10) {
            // 纯色快捷条
            HStack(spacing: 8) {
                Label("纯色", systemImage: "paintpalette")
                    .help("应用到所有已启用的设备")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 8) {
                    colorDot(colors, .warmWhite, rgb: (255, 190, 110), label: "暖白")
                    colorDot(colors, .red, rgb: (255, 40, 40), label: "红色")
                    colorDot(colors, .green, rgb: (40, 255, 80), label: "绿色")
                    colorDot(colors, .blue, rgb: (40, 120, 255), label: "蓝色")
                    colorDot(colors, .purple, rgb: (180, 50, 255), label: "紫色")
                    colorDot(colors, .black, rgb: (0, 0, 0), label: "纯黑 / 熄灭")
                }
            }

            if let deviceID = controller.config.menuEffectsDeviceID {
                HStack {
                    Label("特效", systemImage: "sparkles")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .help("应用到所有已启用的 WLED 灯带")
                    Spacer()
                    Button("更多…") { onEffects(deviceID) }
                        .buttonStyle(.link).controlSize(.small)
                        .accessibilityLabel("更多特效")
                        .help("浏览和搜索 WLED 特效")
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(Self.quickEffects) { effect in
                        effectTile(effect, isActive: activeEffect == effect.id)
                    }
                }
            }

            if controller.config.instances.contains(where: { $0.isEnabled && controller.canResumeSync(for: $0.id) }) {
                Button {
                    Task {
                        for inst in controller.config.instances where inst.isEnabled && controller.canResumeSync(for: inst.id) {
                            await controller.resumeLiveStream(id: inst.id)
                        }
                    }
                } label: {
                    Label("恢复同步", systemImage: "tv.and.mediabox")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .help("恢复已暂停灯带的屏幕同步")
                .transition(.opacity.animation(motion ? .easeOut(duration: 0.16) : nil))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in onSizeChange() }
    }

    private func effectTile(_ effect: QuickEffect, isActive: Bool) -> some View {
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
                    .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                    .feedback(for: isActive)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help("切换 WLED 特效：\(effect.title)")
    }

    private func colorDot(_ selections: [WLEDSelection], _ color: Color, rgb: (Int, Int, Int), label: String) -> some View {
        let selected = !selections.isEmpty && selections.allSatisfy {
            $0.matchesColor(r: rgb.0, g: rgb.1, b: rgb.2)
        }
        return Button {
            Task {
                for inst in controller.config.instances where inst.isEnabled {
                    await controller.setSolidColor(id: inst.id, r: rgb.0, g: rgb.1, b: rgb.2)
                }
            }
        } label: {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(selected ? (rgb.1 >= 180 ? Color.black : Color.white) : color, color)
                .font(.title2)
                .overlay(Circle().strokeBorder(Color.secondary, lineWidth: 0.6))
                .contentTransition(motion ? .symbolEffect(.replace) : .identity)
                .feedback(for: selected)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(label)
    }

    private var footerSection: some View {
        HStack {
            Button("设置", systemImage: "gearshape", action: onOpenApp).controlSize(.small)
                .help("打开 WGlow 设置")
            Spacer()
            Button("退出", systemImage: "rectangle.portrait.and.arrow.right", action: onQuit)
                .controlSize(.small)
                .help("退出 WGlow")
        }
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

