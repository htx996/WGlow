import SwiftUI
import AppKit
import HyperionCore

struct MenuBarView: View {
    @ObservedObject var controller: AppController
    var onOpenApp: () -> Void = {}
    var onQuit: () -> Void = { NSApp.terminate(nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            Divider()
                .opacity(0.35)

            if !controller.hasPermission {
                permissionBanner
            }

            if let err = controller.globalError, !err.isEmpty {
                errorBanner(err)
            }
            if let message = controller.displayWaitMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.isWaitingForResume {
                Text("已暂停 · 等待解锁或实际键鼠操作后恢复")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            instancesSection

            Divider()
                .opacity(0.35)

            quickColorSection

            Divider()
                .opacity(0.35)

            footerSection
        }
        .padding(14)
        .frame(width: 330)
        .background(Color.clear)
    }

    private var headerSection: some View {
        HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(overallStatusColor)
                    .frame(width: 8, height: 8)
                Text("WGlow")
                    .font(.headline)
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
                Text("授权后才可使用 ScreenCaptureKit 抓屏")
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
        Text(text)
            .font(.caption2)
            .foregroundStyle(.red)
            .lineLimit(3)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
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
                Toggle("", isOn: Binding(
                    get: { controller.config.instances.first(where: { $0.id == instID })?.isEnabled ?? false },
                    set: { val in controller.setInstanceEnabled(id: instID, enabled: val) }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)

                Circle()
                    .fill(instanceStatusColor(inst: inst, state: state))
                    .frame(width: 7, height: 7)

                Text(inst.name)
                    .font(.subheadline.weight(.medium))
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
                    .help(info.isOn ? "关闭 WLED" : "打开 WLED")
                }

                Button {
                    controller.openWebUI(for: inst.id)
                } label: {
                    Image(systemName: "globe")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("打开 Web 管理页")
            }

            if !state.stage.isEmpty && inst.isEnabled {
                Text(state.stage + (state.socketConnected ? " · WebSocket" : ""))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if state.isPausedForOverride {
                Text("屏幕同步已暂停")
                    .font(.caption2)
                    .foregroundStyle(.orange)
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
            if let err = state.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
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
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
        )
    }

    private struct QuickEffect: Identifiable {
        let id: Int
        let title: String
        let icon: String
        let colors: [Color]
    }

    private static let quickEffects: [QuickEffect] = [
        QuickEffect(id: 9, title: "彩虹", icon: "rainbow", colors: [.red, .yellow, .green, .blue, .purple]),
        QuickEffect(id: 38, title: "极光", icon: "wind", colors: [.mint, .cyan, .purple]),
        QuickEffect(id: 66, title: "火焰", icon: "flame.fill", colors: [.orange, .red]),
        QuickEffect(id: 101, title: "海浪", icon: "water.waves", colors: [.cyan, .blue]),
        QuickEffect(id: 76, title: "流星", icon: "sparkles", colors: [.indigo, .cyan]),
        QuickEffect(id: 2, title: "呼吸", icon: "waveform.path.ecg", colors: [.warmWhite, .pink])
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
                if hasOverrideActive {
                    Button {
                        Task {
                            for inst in controller.config.instances where inst.isEnabled {
                                await controller.resumeLiveStream(id: inst.id)
                            }
                        }
                    } label: {
                        Label("恢复流光溢彩", systemImage: "tv.and.mediabox")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        Task {
                            for inst in controller.config.instances where inst.isEnabled {
                                await controller.resumeLiveStream(id: inst.id)
                            }
                        }
                    } label: {
                        Label("恢复流光溢彩", systemImage: "tv.and.mediabox")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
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
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
        )
    }

    private func effectTile(_ effect: QuickEffect) -> some View {
        let isActive = controller.config.instances.contains { inst in
            let st = controller.state(for: inst.id)
            return inst.isEnabled && inst.backendKind == .wled
                && st.isPausedForOverride
                && st.wledInfo?.currentEffectID == effect.id
        }
        let gradient = LinearGradient(
            colors: effect.colors,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        return Button {
            Task {
                for inst in controller.config.instances where inst.isEnabled && inst.backendKind == .wled {
                    await controller.triggerWLEDEffect(id: inst.id, effectID: effect.id)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(gradient)
                    .frame(width: 14, height: 14)
                    .overlay(
                        Image(systemName: effect.icon)
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.white)
                    )
                Text(effect.title)
                    .font(.caption.weight(isActive ? .semibold : .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(isActive ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.75) : Color.white.opacity(0.18), lineWidth: isActive ? 1.0 : 0.6)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(!hasEnabledWLED)
        .opacity(hasEnabledWLED ? 1.0 : 0.45)
        .help("切换 WLED 特效：\(effect.title)")
    }

    private func colorDot(_ color: Color, rgb: (Int, Int, Int), label: String) -> some View {
        let isBlack = rgb.0 == 0 && rgb.1 == 0 && rgb.2 == 0
        return Button {
            Task {
                for inst in controller.config.instances where inst.isEnabled {
                    await controller.setSolidColor(id: inst.id, r: rgb.0, g: rgb.1, b: rgb.2)
                }
            }
        } label: {
            Circle()
                .fill(color)
                .frame(width: 18, height: 18)
                .overlay(
                    Circle().stroke(isBlack ? Color.white.opacity(0.45) : Color.primary.opacity(0.18), lineWidth: 1)
                )
                .shadow(color: isBlack ? .clear : color.opacity(0.35), radius: 2, y: 1)
        }
        .buttonStyle(.plain)
        .help(label)
    }

    private var footerSection: some View {
        HStack {
            Toggle("开机自启", isOn: Binding(
                get: { controller.launchAtLogin },
                set: { controller.applyLaunchAtLogin($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)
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

