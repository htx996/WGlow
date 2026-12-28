import SwiftUI
import AppKit
import UniformTypeIdentifiers
import HyperionCore

private struct SettingsFormHeight: ViewModifier {
    let tab: Int
    let report: (CGFloat) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geometry in
                ceil(geometry.contentSize.height)
            } action: { _, value in
                if value > 0 { report(value) }
            }
        } else {
            // macOS 14 has no scroll geometry callback. Keep longer forms scrollable.
            content.onChange(of: tab, initial: true) { _, page in
                switch page {
                case 4: report(WindowLayout.generalHeight - 52)
                case 5: report(360)
                default: report(WindowLayout.settingsHeightLimit)
                }
            }
        }
    }
}

struct SettingsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var controller: AppController

    var onDiagnostics: () -> Void = {}
    var onEffects: (UUID) -> Void = { _ in }
    var onContentHeight: (CGFloat) -> Void = { _ in }
    // Geometry is an input to AppKit, not to the form. Publishing intermediate
    // measurements would rebuild all controls during a tab or disclosure change.
    @MainActor private final class PageSize: ObservableObject {
        private var form: CGFloat = 0
        private var footer: CGFloat = 0
        private var pending: Task<Void, Never>?

        func update(form: CGFloat? = nil, footer: CGFloat? = nil, report: @escaping (CGFloat) -> Void) {
            let previous = self.form + self.footer
            if let form { self.form = form }
            if let footer { self.footer = footer }
            let total = self.form + self.footer
            guard self.form > 0, total != previous else { return }
            pending?.cancel()
            pending = Task {
                // Coalesce the successive row estimates of a grouped form.
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                report(total)
            }
        }

        func reset() {
            pending?.cancel()
            form = 0
            footer = 0
        }
    }
    @StateObject private var size = PageSize()

    private struct TabItem: Identifiable {
        let id: Int
        let title: String
        let icon: String
    }

    private func tabs(for kind: OutputBackendKind?) -> [TabItem] {
        let about = TabItem(id: 5, title: "关于", icon: "info.circle")
        guard let kind else {
            return [TabItem(id: 0, title: "欢迎", icon: "hand.wave"), about]
        }
        var tabs = [
            TabItem(id: 4, title: "通用", icon: "gearshape"),
            TabItem(id: 0, title: "设备", icon: "network")
        ]
        if kind == .wled {
            tabs.append(TabItem(id: 1, title: "布局", icon: "light.strip.2"))
            tabs.append(TabItem(id: 2, title: "色彩", icon: "paintpalette"))
        }
        tabs.append(TabItem(id: 3, title: "屏幕", icon: "display"))
        tabs.append(about)
        return tabs
    }

    var body: some View {
        let availableTabs = tabs(for: controller.selectedInstance?.backendKind)
        let activeTab = availableTabs.contains(where: { $0.id == controller.selectedSettingsTab })
            ? controller.selectedSettingsTab
            : 0

        VStack(spacing: 0) {
            // Replace the form once. Fading both grouped forms during a window
            // resize forces AppKit to lay out every row on every animation frame.
            Group {
                if activeTab == 5 {
                    AboutView()
                } else if let idx = controller.selectedInstanceIndex {
                    switch activeTab {
                    case 1: layoutTab(index: idx)
                    case 2: colorAndSmoothingTab(index: idx)
                    case 3: captureTab(index: idx)
                    case 4: generalTab
                    default: connectionTab(index: idx)
                    }
                } else {
                    welcomeForm
                }
            }
            .modifier(SettingsFormHeight(tab: activeTab) { height in
                let selected = controller.selectedSettingsTab
                guard activeTab == selected || (activeTab == 0 && !availableTabs.contains(where: { $0.id == selected })) else { return }
                size.update(form: height, report: onContentHeight)
            })
            .animation(nil, value: activeTab)
            .id(controller.selectedInstance?.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 0) {
                if activeTab != 5 && (!controller.config.needsSetup || activeTab != 0) {
                    settingsFooter(tab: activeTab)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                size.update(footer: height, report: onContentHeight)
            }
        }
        .onDisappear { size.reset() }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("设置分类", selection: Binding(
                    get: { activeTab },
                    set: { next in
                        guard next != activeTab else { return }
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        controller.selectedSettingsTab = next
                    }
                )) {
                    ForEach(availableTabs) { item in
                        Label(item.title, systemImage: item.icon).tag(item.id)
                    }
                }
                .labelsHidden()
                .labelStyle(.titleAndIcon)
                .pickerStyle(.segmented)
                .fixedSize()
            }
        }
        .environment(\.windowMotion, !reduceMotion)
        .sheet(isPresented: $controller.isPresentingAddWLEDSheet, onDismiss: {
            controller.dismissAddWLEDSheet()
        }) {
            AddWLEDInstanceSheet(controller: controller)
        }
        .sheet(
            isPresented: Binding(
                get: { controller.renamingInstanceID != nil },
                set: { if !$0 { controller.cancelRenameInstance() } }
            )
        ) {
            RenameInstanceSheet(controller: controller)
        }
    }

    private var permissionRow: some View {
        HStack {
            Label(controller.hasPermission ? "已允许屏幕录制" : "允许屏幕录制",
                  systemImage: controller.hasPermission ? "checkmark.circle.fill" : "display")
            Spacer()
            if !controller.hasPermission {
                Button("授权") {
                    controller.flushConfigSave()
                    controller.requestPermissionAndOpenSettings()
                }
                Button("重新检查") { Task { await controller.refreshDisplays() } }
            }
        }
    }

    private var welcomeForm: some View {
        Form {
            Section {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 64, height: 64)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("欢迎使用 WGlow").font(.title2.bold())
                        Text("让灯带跟随屏幕变色。关闭窗口后，可从菜单栏的 W 图标继续设置。")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("1  ·  连接灯带") {
                Text("将 Mac 和 WLED 连接到同一局域网。请允许访问本地网络，添加后点击「开始同步」。")
                HStack {
                    Button("扫描 WLED…") { controller.presentAddWLEDSheet() }
                        .buttonStyle(.borderedProminent)
                    Button("输入 IP 或域名…") { controller.presentAddWLEDSheet(autoScan: false) }
                    Spacer()
                    Button("使用 Hyperion.ng / HyperHDR…") { controller.addInstance(kind: .hyperion) }
                }
            }
            Section("2  ·  授权与同步") {
                permissionRow
                Text("直连 WLED 时在本机取色。使用 Hyperion.ng 时会向所选服务器发送缩小的屏幕画面。授权后如系统要求，请重新打开 WGlow。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("已有 WGlow 配置？") {
                    Button("导入配置…") { presentImportConfigPanel() }
                }
                if controller.configBackupIsError, let message = controller.configBackupMessage {
                    Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func firstSyncSection(_ inst: LEDInstanceConfig) -> some View {
        Section("完成首次设置") {
            permissionRow
            if inst.backendKind == .wled {
                Text("请在「布局」核对四边数量和起点。同步默认跟随主显示器，可在「屏幕」中调整。")
                    .foregroundStyle(.secondary)
            } else {
                Text("请先核对下方 Hyperion.ng 的主机地址和端口，再开始同步。")
                    .foregroundStyle(.secondary)
            }
            let state = controller.state(for: inst.id)
            if let message = controller.displayWaitMessage ?? controller.globalError ?? state.lastError {
                Label(message, systemImage: "exclamationmark.circle").font(.callout)
            } else if inst.backendKind == .wled ? state.wledInfo != nil : state.hyperionInfo != nil {
                Label("已读取设备信息", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            HStack {
                Button("关闭引导") { controller.finishSetup() }
                    .disabled(controller.captureRequested)
                Spacer()
                Button("测试连接") {
                    Task { await controller.refreshDeviceInfo(for: inst.id) }
                }
                Button(controller.captureRequested ? "停止" : "开始同步") {
                    controller.toggleCapture()
                }
                .primaryActionStyle()
                .disabled(!controller.hasPermission && !controller.captureRequested)
            }
        }
    }

    // MARK: - Safe UUID-Keyed Instance Binding

    private func instanceBinding<T>(_ id: UUID, _ keyPath: WritableKeyPath<LEDInstanceConfig, T>, fallback: T) -> Binding<T> {
        Binding(
            get: {
                controller.config.instances.first(where: { $0.id == id })?[keyPath: keyPath] ?? fallback
            },
            set: { newValue in
                guard let idx = controller.config.instances.firstIndex(where: { $0.id == id }) else { return }
                controller.config.instances[idx][keyPath: keyPath] = newValue
            }
        )
    }

    @ViewBuilder
    private func settingsFooter(tab: Int) -> some View {
        let canSwitch = controller.config.instances.count > 1 && tab != 0 && tab != 4
        let canStart = tab == 0 || tab == 3
        let hasDevices = controller.config.instances.contains(where: \.isEnabled)
        let message = controller.displayWaitMessage ?? controller.globalError

        if message != nil || canStart || canSwitch {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).lineLimit(2).help(message)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if canStart || canSwitch {
                    HStack(spacing: 10) {
                        if canSwitch, let selected = controller.selectedInstance {
                            Picker("当前设备", selection: Binding(
                                get: { controller.selectedInstance?.id ?? selected.id },
                                set: { id in
                                    guard controller.config.instances.contains(where: { $0.id == id }) else { return }
                                    NSApp.keyWindow?.makeFirstResponder(nil)
                                    controller.config.selectedInstanceID = id
                                }
                            )) {
                                ForEach(controller.config.instances) { item in Text(item.name).tag(item.id) }
                            }
                            .lineLimit(1).frame(maxWidth: 360, alignment: .leading)
                            .help(selected.name)
                        } else if !hasDevices {
                            Text("请先启用一台设备。").foregroundStyle(.secondary)
                        } else if controller.isCapturing && message == nil {
                            Text(tab == 3 ? "采集设置在重启同步后生效。" : "连接和输出设置在重启同步后生效。")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if canStart {
                            Button(controller.captureRequested ? "重启同步" : "开始同步",
                                   systemImage: controller.captureRequested ? "arrow.clockwise" : "play.fill") {
                                Task { await controller.restartCapture() }
                            }
                            .primaryActionStyle().fixedSize()
                            .disabled(!hasDevices)
                            .help(hasDevices ? "应用当前设置并开始屏幕同步" : "请先在设备页启用一台设备")
                        }
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
    }

    // MARK: - General

    private var generalTab: some View {
        Form {
            if !controller.hasPermission { Section { permissionRow } }
            Section("启动与外观") {
                Toggle("登录时打开 WGlow", isOn: Binding(
                    get: { controller.launchAtLogin }, set: { controller.applyLaunchAtLogin($0) }
                )).disabled(!LaunchAtLoginManager.isBundledApp)
                Toggle("启动时自动同步", isOn: $controller.config.autoStartCaptureOnLaunch)
                Picker("菜单栏图标", selection: $controller.config.menuBarIconStyle) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .help("同步时使用所选样式，停止同步后图标变暗。")
            }
            Section("灯带电源") {
                Picker("停止同步时", selection: $controller.config.powerPolicy.onStop) {
                    ForEach(WLEDReleasePower.allCases) { action in Text(action.displayName).tag(action) }
                }
                Picker("退出时", selection: $controller.config.powerPolicy.onQuit) {
                    ForEach(WLEDReleasePower.allCases) { action in Text(action.displayName).tag(action) }
                }
                DisclosureGroup("高级设置") {
                    Toggle("锁屏时暂停并关灯", isOn: $controller.config.powerPolicy.suspendOnLock)
                    Toggle("显示器熄屏时暂停并关灯", isOn: $controller.config.powerPolicy.suspendOnDisplaySleep)
                    Toggle("系统休眠时暂停并关灯", isOn: $controller.config.powerPolicy.suspendOnSystemSleep)
                    Toggle("解锁或操作后自动恢复", isOn: $controller.config.powerPolicy.resumeAfterWake)
                }
            }
            .help("电源设置适用于直连的 WLED。Hyperion 和 HyperHDR 只释放当前输入。")
            Section("配置与诊断") {
                HStack(spacing: 10) {
                    Button {
                        presentExportConfigPanel()
                    } label: {
                        Label("导出配置…", systemImage: "square.and.arrow.up")
                    }
                    .controlSize(.small)

                    Button {
                        presentImportConfigPanel()
                    } label: {
                        Label("导入配置…", systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small)

                    Spacer()
                    Button("诊断…", systemImage: "waveform.path.ecg", action: onDiagnostics)
                        .controlSize(.small)
                }
                if let msg = controller.configBackupMessage {
                    Label(msg, systemImage: controller.configBackupIsError ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.callout)
                        .foregroundStyle(controller.configBackupIsError ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Devices

    private func deviceRow(_ inst: LEDInstanceConfig, isSelected: Bool) -> some View {
        let canDelete = controller.config.instances.count > 1
        let rt = controller.state(for: inst.id)
        return HStack(spacing: 8) {
            Toggle("让\(inst.name)参与同步", isOn: Binding(
                get: { controller.config.instances.first(where: { $0.id == inst.id })?.isEnabled ?? false },
                set: { val in controller.setInstanceEnabled(id: inst.id, enabled: val) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .help("让\(inst.name)参与同步")

            Button {
                if !isSelected {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    controller.config.selectedInstanceID = inst.id
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: inst.backendKind == .wled ? "light.strip.2" : "server.rack")
                        .foregroundStyle(inst.isEnabled ? instanceStatusColor(rt.status) : .secondary)
                        .frame(width: 18)
                        .help(inst.isEnabled ? rt.status.label : "已停用")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(inst.name)
                            .font(.body.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1).truncationMode(.middle)
                            .help(inst.name)
                        if canDelete {
                            let host = inst.backendKind == .wled ? inst.wled.host : inst.hyperion.host
                            Text("\(inst.backendKind.shortName) · \(host)")
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .help(host)
                        }
                    }
                    .frame(minWidth: canDelete ? 80 : nil, alignment: .leading)
                    if isSelected && canDelete {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.tint)
                            .help("当前编辑的设备")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button("重命名", systemImage: "pencil") {
                controller.beginRenameInstance(inst)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .accessibilityLabel("重命名设备 \(inst.name)")
            .help("重命名设备")

            if canDelete {
                RemoveDeviceButton(controller: controller, device: inst)
            }

            Spacer(minLength: 0)
            if inst.backendKind == .wled, let info = rt.wledInfo {
                stripControls(inst, info: info)
            }
        }
        .padding(.vertical, 3)
        .transition(.opacity)
    }

    private func stripControls(_ inst: LEDInstanceConfig, info: WLEDDeviceInfo) -> some View {
        HStack(spacing: 10) {
            if controller.canResumeSync(for: inst.id) {
                Button {
                    Task { await controller.resumeLiveStream(id: inst.id) }
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("恢复同步")
                        Image(systemName: "display")
                    }
                }
                .controlSize(.small)
                .help("恢复屏幕同步")
                .accessibilityLabel("恢复\(inst.name)的屏幕同步")
            }
            HardwareBrightness(controller: controller, device: inst, brightness: info.brightness)
                .frame(minWidth: 150, idealWidth: 196, maxWidth: 196)
            Button("特效…", systemImage: "sparkles") { onEffects(inst.id) }
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("\(inst.name)的特效")
            HStack(spacing: 6) {
                Image(systemName: "power").foregroundStyle(.secondary).accessibilityHidden(true)
                DevicePowerSwitch(controller: controller, device: inst, isOn: info.isOn)
                    .labelsHidden()
                    .fixedSize()
            }
        }
    }

    private func connectionTab(index: Int) -> some View {
        let selectedInst = controller.config.instances[index]
        let selectedID = selectedInst.id

        return Form {
            if controller.config.needsSetup { firstSyncSection(selectedInst) }
            Section("我的设备") {
                ForEach(controller.config.instances) { inst in
                    deviceRow(inst, isSelected: inst.id == selectedID)
                }
                .feedback(for: controller.config.instances.map(\.id))

                HStack(spacing: 8) {
                    Button {
                        controller.presentAddWLEDSheet(autoScan: true)
                    } label: {
                        Label("添加 WLED…", systemImage: "plus")
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)

                    Menu("更多") {
                        Button("通过 IP 或域名添加…", systemImage: "network") {
                            controller.presentAddWLEDSheet(autoScan: false)
                        }
                        Button("添加 Hyperion.ng / HyperHDR", systemImage: "server.rack") {
                            controller.addInstance(kind: .hyperion)
                        }
                        Divider()
                        Button("复制当前设备", systemImage: "plus.square.on.square") {
                            controller.duplicateSelectedInstance()
                        }
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .controlSize(.small)

                    Spacer()
                }
            }

            if controller.recoveringWLED || !controller.pendingWLEDRecovery.isEmpty {
                Section("WLED 接管恢复") {
                    Text("仅恢复同步参数，保留当前电源、亮度和颜色。若已更换设备，可移除本机记录。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(controller.pendingWLEDRecovery.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                        HStack {
                            Text(controller.pendingWLEDRecovery[id] ?? "").font(.caption)
                            Spacer()
                            Button("移除记录", role: .destructive) { controller.discardWLEDRecovery(id: id) }
                        }
                    }
                    Button(controller.recoveringWLED ? "正在检查设备…" : "重试恢复") {
                        Task { await controller.retryWLEDRecovery() }
                    }
                }
                .disabled(controller.recoveringWLED)
            }

            Section("连接") {
                Picker("连接方式", selection: instanceBinding(selectedID, \.backendKind, fallback: selectedInst.backendKind)) {
                    ForEach(OutputBackendKind.allCases) { kind in
                        Text(kind == .wled ? "直连 WLED" : "Hyperion.ng / HyperHDR").tag(kind)
                    }
                }
                if selectedInst.backendKind == .wled {
                    TextField("主机地址", text: instanceBinding(selectedID, \.wled.host, fallback: selectedInst.wled.host))
                    DisclosureGroup("端口设置") {
                        HStack(spacing: 16) {
                            labeledPortField("DDP 端口", value: instanceBinding(selectedID, \.wled.ddpPort, fallback: selectedInst.wled.ddpPort))
                            labeledPortField("HTTP 端口", value: instanceBinding(selectedID, \.wled.httpPort, fallback: selectedInst.wled.httpPort))
                        }
                    }
                } else {
                    TextField("主机地址", text: instanceBinding(selectedID, \.hyperion.host, fallback: selectedInst.hyperion.host))
                    DisclosureGroup("高级连接设置") {
                        HStack(spacing: 16) {
                            labeledPortField("FlatBuffers 端口", value: instanceBinding(selectedID, \.hyperion.flatBufferPort, fallback: selectedInst.hyperion.flatBufferPort))
                            labeledPortField("HTTP/JSON-RPC 端口", value: instanceBinding(selectedID, \.hyperion.httpPort, fallback: selectedInst.hyperion.httpPort))
                        }
                        Toggle("使用 HTTPS", isOn: instanceBinding(selectedID, \.hyperion.useHTTPS, fallback: selectedInst.hyperion.useHTTPS))
                        HStack(spacing: 16) {
                            TextField("来源名称 (Origin)", text: instanceBinding(selectedID, \.hyperion.origin, fallback: selectedInst.hyperion.origin))
                            labeledNumberField(
                                "优先级 (Priority)",
                                value: Binding(
                                    get: { Int(controller.config.instances.first(where: { $0.id == selectedID })?.hyperion.priority ?? selectedInst.hyperion.priority) },
                                    set: { val in
                                        guard let idx = controller.config.instances.firstIndex(where: { $0.id == selectedID }) else { return }
                                        controller.config.instances[idx].hyperion.priority = Int32(val)
                                    }
                                ),
                                minValue: 100,
                                maxValue: 199
                            )
                        }
                        SecureField("Auth Token（可选）", text: instanceBinding(selectedID, \.hyperion.authToken, fallback: selectedInst.hyperion.authToken))
                    }
                }
            }

            deviceControls(index: index)
        }
        .formStyle(.grouped)
        .task(id: selectedID) {
            guard selectedInst.backendKind == .wled, controller.state(for: selectedID).wledInfo == nil,
                  !controller.captureRequested, WLEDServerConfig.isValidHost(selectedInst.wled.host) else { return }
            await controller.refreshDeviceInfo(for: selectedID)
        }
    }

    private func presentExportConfigPanel() {
        let panel = NSSavePanel()
        panel.title = "导出 WGlow 配置"
        if controller.config.instances.contains(where: { !$0.hyperion.authToken.isEmpty }) {
            panel.message = "配置文件包含明文访问令牌，请妥善保管，勿公开分享。"
        }
        panel.nameFieldStringValue = "WGlow-config.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            controller.exportConfig(to: url)
        }
    }

    private func presentImportConfigPanel() {
        let panel = NSOpenPanel()
        panel.title = "导入 WGlow 配置"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            controller.importConfig(from: url)
        }
    }

    private func instanceStatusColor(_ status: ConnectionStatus) -> Color {
        switch status {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .disconnected: return .secondary
        }
    }

    // MARK: - Tab 2: WLED Layout + Preview

    private func layoutTab(index: Int) -> some View {
        let layout = controller.config.instances[index].wled.layout
        let instID = controller.config.instances[index].id
        let reportedLEDs = controller.state(for: instID).wledInfo?.ledCount ?? 0
        let binding = instanceBinding(instID, \.wled.layout, fallback: layout)
        let positions = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
        let physical = WLEDDDPProtocol.activePhysicalIndices(layout: layout)
        let isLocatingEdges = controller.locatingInstanceID == instID && controller.locatorMode == .edges
        let isCornerWizard = controller.locatingInstanceID == instID && controller.locatorMode == .cornerWizard
        let ringCount = controller.cornerWizardRingCount(for: layout)

        return Form {
            Section(layout.mappingSummary) {
                LEDLayoutPreview(
                    layout: layout, positions: positions, physIndices: physical,
                    isLocating: isLocatingEdges || isCornerWizard,
                    isCornerWizard: isCornerWizard,
                    cursorIndex: controller.cornerWizardCursor
                ) { newBaseIndex in
                    binding.wrappedValue.startOffset = newBaseIndex
                }
                .frame(height: 172)
                .help("点按灯珠设置起始位置")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)

                if !isCornerWizard {
                    startPositionRow(binding, start: positions.first)
                        .disabled(physical.isEmpty)
                }

                HStack(spacing: 10) {
                    Text("灯带走向")
                    Spacer()
                    Picker("灯带走向", selection: Binding(
                        get: { binding.wrappedValue.clockwise },
                        set: { binding.wrappedValue.setDirection(clockwise: $0) }
                    )) {
                        Label("顺时针", systemImage: "arrow.clockwise").tag(true)
                        Label("逆时针", systemImage: "arrow.counterclockwise").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .disabled(isCornerWizard)
                    Divider().frame(height: 16)
                    Button(isCornerWizard ? "退出向导" : "四角向导") {
                        controller.toggleCornerWizard(for: instID)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .tint(isCornerWizard ? .orange : .accentColor)
                    Button(isLocatingEdges ? "停止定位" : "四边分色定位") {
                        controller.toggleStartLEDLocator(for: instID)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    .tint(isLocatingEdges ? .orange : .accentColor)
                }

                if isCornerWizard {
                    cornerWizardPanel(instID: instID, layout: layout, ringCount: ringCount)
                }

                if reportedLEDs > 0 && reportedLEDs != layout.outputLEDCount {
                    Text("灯珠数不匹配：设备 \(reportedLEDs) 颗，输出 \(layout.outputLEDCount) 颗。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("四边灯珠数") {
                HStack(spacing: 8) {
                    edgeCount(.top, color: .red, layout: binding)
                    Divider()
                    edgeCount(.bottom, color: .blue, layout: binding)
                    Divider()
                    edgeCount(.left, color: .yellow, layout: binding)
                    Divider()
                    edgeCount(.right, color: .green, layout: binding)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4)
                DisclosureGroup("取色深度") {
                    sliderRow("上、下边缘", value: $controller.config.instances[index].wled.layout.hDepthRatio, range: 0.02...0.30, format: "%.2f")
                    sliderRow("左、右边缘", value: $controller.config.instances[index].wled.layout.vDepthRatio, range: 0.02...0.30, format: "%.2f")
                }
            }

            DisclosureGroup("硬件灯珠数与屏蔽范围") {
                HStack(spacing: 12) {
                    labeledNumberField("硬件总数", value: $controller.config.instances[index].wled.layout.hardwareLEDCount, maxValue: 16384)
                    labeledNumberField("黑名单起始", value: $controller.config.instances[index].wled.layout.blacklistStart, maxValue: 16384)
                    labeledNumberField("黑名单数量", value: $controller.config.instances[index].wled.layout.blacklistCount, maxValue: 16384)
                }
                if layout.leadingBlacklistCount > 0 {
                    HStack(spacing: 8) {
                        Text("前置屏蔽（向导记录）：0..\(layout.leadingBlacklistCount - 1)（共 \(layout.leadingBlacklistCount) 颗）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("清除") {
                            controller.config.instances[index].wled.layout.leadingBlacklistCount = 0
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func cornerWizardPanel(instID: UUID, layout: WLEDLayoutConfig, ringCount: Int) -> some View {
        let maxIdx = max(0, ringCount - 1)
        let clampedCursor = max(0, min(maxIdx, controller.cornerWizardCursor))
        let cornerOrder: [WLEDStartCorner] = [.topLeft, .topRight, .bottomRight, .bottomLeft]
        let nextCorner = cornerOrder.first { controller.cornerWizardCorners[$0] == nil }
        let previewResult = controller.previewCornerWizardResult(for: layout)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("白灯编号")
                    .font(.caption.weight(.medium))
                    .frame(width: 56, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(clampedCursor) },
                        set: { controller.cornerWizardCursor = Int($0.rounded()) }
                    ),
                    in: 0...Double(maxIdx),
                    step: 1
                )
                let cursor = Binding<Int>(
                    get: { min(maxIdx, max(0, controller.cornerWizardCursor)) },
                    set: { controller.cornerWizardCursor = $0 }
                )
                EditableIntField(value: cursor, maxValue: maxIdx, alignment: .center)
                    .frame(width: 62, height: 22)
                    .accessibilityLabel("白灯编号")
                Stepper("调整白灯编号", value: cursor, in: 0...maxIdx)
                    .labelsHidden().fixedSize()
                Text("/ \(maxIdx)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Text("有效范围（可选）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let startLabel = controller.cornerWizardActiveStart.map { "起点 \($0)" } ?? "设为起点"
                Button(startLabel) {
                    if controller.cornerWizardActiveStart == clampedCursor {
                        controller.clearActiveStart()
                    } else {
                        controller.recordActiveStart(for: instID)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(controller.cornerWizardActiveStart != nil ? .orange : .secondary)
                .help("例如从第 3 颗（索引 2）开始，则前面的 0..1 自动进入黑名单（再次点击取消）")

                let endLabel = controller.cornerWizardActiveEnd.map { "终点 \($0)" } ?? "设为终点"
                Button(endLabel) {
                    if controller.cornerWizardActiveEnd == clampedCursor {
                        controller.clearActiveEnd()
                    } else {
                        controller.recordActiveEnd(for: instID)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(controller.cornerWizardActiveEnd != nil ? .orange : .secondary)
                .help("如果灯带过长与前端重叠，把白灯停在重叠前最后一颗后点此记录（再次点击取消）")
                Spacer()
            }

            HStack(spacing: 6) {
                ForEach(cornerOrder) { corner in
                    let recorded = controller.cornerWizardCorners[corner]
                    let isNext = corner == nextCorner
                    let label = recorded.map { "\(corner.displayName): \($0)" } ?? corner.displayName
                    Button(label) {
                        controller.recordCorner(corner, for: instID)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(recorded != nil ? .green : (isNext ? .accentColor : .secondary))
                    .frame(maxWidth: .infinity)
                }
            }

            HStack(spacing: 8) {
                if let res = previewResult {
                    switch res {
                    case .success(let calc):
                        let blParts: [String] = {
                            var parts: [String] = []
                            if calc.leadingBlacklistCount > 0 {
                                parts.append("前置黑名单 0..\(calc.leadingBlacklistCount - 1)")
                            }
                            if calc.blacklistCount > 0 {
                                let end = calc.blacklistStart + calc.blacklistCount - 1
                                let prefix = calc.autoTrimmedExcess > 0 ? "自动黑名单" : "黑名单"
                                parts.append("\(prefix) \(calc.blacklistStart)..\(end)")
                            }
                            return parts
                        }()
                        let blText = blParts.isEmpty ? "" : " · " + blParts.joined(separator: " / ")
                        let preview = WLEDLayoutConfig(topCount: calc.topCount, rightCount: calc.rightCount,
                            bottomCount: calc.bottomCount, leftCount: calc.leftCount, startCorner: calc.startCorner,
                            clockwise: calc.clockwise, startOffset: calc.startOffset)
                        Text("\(calc.clockwise ? "顺时针" : "逆时针") · 上\(calc.topCount)/右\(calc.rightCount)/下\(calc.bottomCount)/左\(calc.leftCount) · 起点在\(preview.screenStart?.screenDescription ?? "未知位置")\(blText)")
                            .font(.caption)
                            .foregroundStyle(.green)
                    case .failure(let err):
                        Text(err.localizedDescription)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } else if let errText = controller.cornerWizardError {
                    Text(errText)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    Text("记录四角可自动识别多余灯珠，也可手动设定有效范围（0–\(maxIdx)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("重置") {
                    controller.resetCornerWizard()
                }
                .controlSize(.small)
                .disabled(controller.cornerWizardCorners.isEmpty && controller.cornerWizardActiveStart == nil && controller.cornerWizardActiveEnd == nil)
                Button("应用并预览") {
                    controller.applyCornerWizard(for: instID)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled({
                    if case .success = previewResult { return false }
                    return true
                }())
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func startPositionRow(_ layout: Binding<WLEDLayoutConfig>, start: WLEDDDPProtocol.LEDPosition?) -> some View {
        if let start {
            let current = layout.wrappedValue
            let number = Binding<Int>(
                get: { (layout.wrappedValue.screenStart?.indexInEdge ?? 0) + 1 },
                set: { layout.wrappedValue.setScreenStart(on: start.edge, number: $0) }
            )
            HStack(spacing: 8) {
                Text("灯带起点")
                Spacer()
                Picker("起点所在边", selection: Binding(
                    get: { start.edge },
                    set: { layout.wrappedValue.setScreenStart(on: $0, number: 1) }
                )) {
                    ForEach([WLEDDDPProtocol.Edge.top, .bottom, .left, .right], id: \.self) { edge in
                        Text(edge.name).tag(edge).disabled(current.count(on: edge) == 0)
                    }
                }
                .labelsHidden().fixedSize()
                Text("\(start.edge.countingOrigin)第")
                EditableIntField(value: number, minValue: 1, maxValue: start.edgeCount, alignment: .center, wraps: true)
                    .frame(width: 52, height: 22)
                    .accessibilityLabel("\(start.edge.name)\(start.edge.countingOrigin)第几颗")
                Stepper("微调起点", onIncrement: {
                    number.wrappedValue = number.wrappedValue % start.edgeCount + 1
                }, onDecrement: {
                    number.wrappedValue = number.wrappedValue == 1 ? start.edgeCount : number.wrappedValue - 1
                })
                .labelsHidden().fixedSize()
                .disabled(start.edgeCount == 1)
                Text("颗")
                Divider().frame(height: 16)
                Menu("移至角落") {
                    ForEach(WLEDStartCorner.allCases) { corner in
                        Button(corner.displayName) {
                            var updated = layout.wrappedValue
                            updated.startCorner = corner
                            updated.startOffset = 0
                            layout.wrappedValue = updated
                        }
                    }
                }
                .fixedSize()
                .help("从选定角落沿灯带走向找到第一颗灯珠")
            }
        } else {
            Text("请先填写四边灯珠数量。").foregroundStyle(.secondary)
        }
    }

    // Retain the starting position while a multi-digit count is partially typed.
    private final class CountEdit: ObservableObject {
        var start: WLEDDDPProtocol.LEDPosition?
    }
    @StateObject private var countEdit = CountEdit()

    private func edgeCount(_ edge: WLEDDDPProtocol.Edge, color: Color, layout: Binding<WLEDLayoutConfig>) -> some View {
        let title = edge.name
        let value = Binding<Int>(
            get: { layout.wrappedValue.count(on: edge) },
            set: { layout.wrappedValue.setCount($0, on: edge, preserving: countEdit.start) }
        )
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(title).fixedSize()
            EditableIntField(value: value, alignment: .center, onEditingChanged: { editing in
                countEdit.start = editing ? layout.wrappedValue.screenStart : nil
            })
                .frame(width: 52, height: 22)
                .accessibilityLabel("\(title)灯珠数量")
            Stepper("调整\(title)灯珠数量", value: value, in: 0...4096)
                .labelsHidden()
                .fixedSize()
                .accessibilityValue("\(value.wrappedValue) 颗")
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Tab 3: Color LUT & Smoothing

    private func importCube(for id: UUID) {
        let panel = NSOpenPanel()
        panel.title = "导入三维色彩查找表"
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        controller.cubeImportError = nil
        Task {
            do {
                let cube = try await Task.detached(priority: .userInitiated) {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount: 16_777_217) ?? Data()
                    return try CubeLUT(name: url.lastPathComponent, data: bytes)
                }.value
                if let i = controller.config.instances.firstIndex(where: { $0.id == id }) {
                    controller.config.instances[i].calibration.cube = cube
                }
            } catch { controller.cubeImportError = error.wglowMessage }
        }
    }

    private func precisionSection(index: Int) -> some View {
        let color = controller.config.instances[index].calibration
        let required = color.cube != nil || controller.config.instances[index].wled.rgbw == true
            || controller.config.instances[index].wled.segments?.isEmpty == false
            || (controller.config.instances[index].capture.dynamicRange ?? .sdr) != .sdr
        return DisclosureGroup("浮点校色与 3D LUT") {
            Toggle("浮点采样与平滑", isOn: Binding(
                get: { required || color.highPrecision == true },
                set: { controller.config.instances[index].calibration.highPrecision = $0 }
            )).disabled(required)
            HStack {
                if let cube = color.cube {
                    Text("\(cube.name) · \(cube.size)³").lineLimit(1).truncationMode(.middle)
                    Button("移除") {
                        controller.config.instances[index].calibration.cube = nil
                        controller.cubeImportError = nil
                    }
                }
                Spacer()
                Button("导入 .cube…") { importCube(for: controller.config.instances[index].id) }
            }
            if let cubeError = controller.cubeImportError { Text(cubeError).font(.caption).foregroundStyle(.red) }
            Text("支持 2–65 阶 RGB 3D LUT，最大 16 MiB。使用 HDR、RGBW 或 LUT 时自动启用浮点处理。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func colorAndSmoothingTab(index: Int) -> some View {
        Form {
            Section("屏幕色彩") {
                sliderRow("亮度", value: $controller.config.instances[index].calibration.brightness, range: 0.05...1.0, format: "%.2f")
                sliderRow("饱和度", value: $controller.config.instances[index].calibration.saturation, range: 0.0...2.5, format: "%.2f")
                DisclosureGroup("取色、伽马与白平衡") {
                    Picker("区域取色", selection: Binding(
                        get: { controller.config.instances[index].calibration.samplingMode ?? .mean },
                        set: { controller.config.instances[index].calibration.samplingMode = $0 }
                    )) {
                        ForEach(ColorSamplingMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .help("线性光平均按 sRGB 解码，均方根平均突出亮部。")
                    sliderRow("Gamma R", value: $controller.config.instances[index].calibration.gammaRed, range: 0.5...4.0, format: "%.2f")
                    sliderRow("Gamma G", value: $controller.config.instances[index].calibration.gammaGreen, range: 0.5...4.0, format: "%.2f")
                    sliderRow("Gamma B", value: $controller.config.instances[index].calibration.gammaBlue, range: 0.5...4.0, format: "%.2f")
                    sliderRow("白平衡 R", value: $controller.config.instances[index].calibration.gainRed, range: 0.2...1.5, format: "%.2f")
                    sliderRow("白平衡 G", value: $controller.config.instances[index].calibration.gainGreen, range: 0.2...1.5, format: "%.2f")
                    sliderRow("白平衡 B", value: $controller.config.instances[index].calibration.gainBlue, range: 0.2...1.5, format: "%.2f")
                    HStack {
                        Text("暗部阈值 \(controller.config.instances[index].calibration.blackThreshold)")
                            .frame(width: 96, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { Double(controller.config.instances[index].calibration.blackThreshold) },
                                set: { controller.config.instances[index].calibration.blackThreshold = UInt8($0.rounded()) }
                            ),
                            in: 0...30,
                            step: 1
                        )
                    }
                }
            }

            Section {
                Toggle("平滑过渡", isOn: $controller.config.instances[index].smoothing.enabled)
                if controller.config.instances[index].smoothing.enabled {
                    sliderRow("过渡时间", value: $controller.config.instances[index].smoothing.timeMs, range: 20...600, format: "%.0f ms")
                    DisclosureGroup("平滑模式与输出频率") {
                        Picker("平滑模式", selection: Binding(
                            get: { controller.config.instances[index].smoothing.mode ?? .exponential },
                            set: { controller.config.instances[index].smoothing.mode = $0 }
                        )) {
                            ForEach(SmoothingMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        Toggle("自适应过渡与暗部降噪", isOn: Binding(
                            get: { controller.config.instances[index].smoothing.adaptive == true },
                            set: { controller.config.instances[index].smoothing.adaptive = $0 }
                        ))
                        sliderRow("输出频率", value: $controller.config.instances[index].smoothing.updateFrequencyHz, range: 15...90, format: "%.0f Hz")
                    }
                }
                DisclosureGroup("暗部归零") {
                    HStack {
                        Text("归零阈值 \(controller.config.instances[index].smoothing.minOutputValue)")
                            .frame(width: 96, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { Double(controller.config.instances[index].smoothing.minOutputValue) },
                                set: { controller.config.instances[index].smoothing.minOutputValue = UInt8($0.rounded()) }
                            ),
                            in: 0...20,
                            step: 1
                        )
                    }
                }
            }
            Section {
                precisionSection(index: index)
                Button("重置色彩与平滑…") {
                    let alert = NSAlert()
                    alert.messageText = "重置色彩与平滑设置？"
                    alert.informativeText = "仅重置当前灯带的校色和平滑参数，并移除已导入的 3D LUT。"
                    alert.addButton(withTitle: "恢复默认")
                    alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                    let id = controller.config.instances[index].id
                    if alert.runModal() == .alertFirstButtonReturn,
                       let i = controller.config.instances.firstIndex(where: { $0.id == id }) {
                        var updated = controller.config.instances[i]
                        updated.calibration = ColorCalibrationConfig()
                        updated.smoothing = SmoothingConfig()
                        controller.config.instances[i] = updated
                        controller.cubeImportError = nil
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Screen

    private func displayPicker(index: Int) -> some View {
        let capture = controller.config.instances[index].capture
        let current = capture.resolvedDisplay(in: controller.displays, allowLegacyFallback: false)
        let automatic = capture.displayID == nil && capture.displayUUID == nil
        let selection = automatic ? "main" : current.map { String($0.id) } ?? "missing"
        return Picker("目标显示器", selection: Binding(
            get: { selection },
            set: { value in
                guard value != "missing" else { return }
                let display = controller.displays.first { String($0.id) == value }
                guard value == "main" || display != nil else { return }
                controller.config.instances[index].capture.selectDisplay(display)
                if controller.displayWaitMessage != nil {
                    Task { await controller.restartCapture() }
                }
            }
        )) {
            Text("自动跟随主显示器").tag("main")
            if selection == "missing" {
                let fallback = controller.config.effectiveDisplay(for: controller.config.instances[index].id, in: controller.displays)
                if !controller.hasPermission {
                    Text("等待屏幕录制授权").tag("missing")
                } else if controller.displays.isEmpty {
                    Text("等待系统提供显示器列表").tag("missing")
                } else {
                    Text(verbatim: fallback.map { "主显示器 · \($0.width) × \($0.height)（单屏自动匹配）" }
                         ?? "已选显示器未连接").tag("missing")
                }
            }
            ForEach(controller.displays) { d in
                Text(verbatim: d.isMain ? "主显示器 · \(d.width) × \(d.height)" : d.displayName).tag(String(d.id))
            }
        }
    }

    private final class QualityChoice: ObservableObject {
        @Published var customID: UUID?
    }
    @StateObject private var quality = QualityChoice()

    @ViewBuilder
    private func qualityPicker(index: Int) -> some View {
        let item = controller.config.instances[index]
        let capture = item.capture
        let sizes = [160, 320, 480, 640]
        let custom = quality.customID == item.id || !sizes.contains(capture.targetWidth)
            || capture.targetWidth * 9 != capture.targetHeight * 16
        Picker("采集分辨率", selection: Binding(
            get: { custom ? 0 : capture.targetWidth },
            set: { width in
                quality.customID = width == 0 ? item.id : nil
                guard sizes.contains(width), let i = controller.config.instances.firstIndex(where: { $0.id == item.id }) else { return }
                var updated = controller.config.instances[i].capture
                updated.targetWidth = width
                updated.targetHeight = width * 9 / 16
                controller.config.instances[i].capture = updated
            }
        )) {
            Text("节能 · 160 × 90").tag(160)
            Text("均衡 · 320 × 180").tag(320)
            Text("精细 · 480 × 270").tag(480)
            Text("最高 · 640 × 360").tag(640)
            Text("自定义").tag(0)
        }
        if custom {
            HStack(spacing: 16) {
                labeledNumberField("宽度", value: $controller.config.instances[index].capture.targetWidth, minValue: 16, maxValue: 640)
                labeledNumberField("高度", value: $controller.config.instances[index].capture.targetHeight, minValue: 9, maxValue: 360)
            }
        }
    }

    private func captureTab(index: Int) -> some View {
        Form {
            if !controller.hasPermission { Section { permissionRow } }
            Section("屏幕采集") {
                HStack {
                    displayPicker(index: index)
                    Button("刷新显示器", systemImage: "arrow.clockwise") {
                        Task { await controller.refreshDisplays() }
                    }
                    .labelStyle(.iconOnly)
                    .help("刷新显示器列表")
                }

                qualityPicker(index: index)
                let fps = controller.config.instances[index].capture.maxFPS
                Picker("帧率", selection: $controller.config.instances[index].capture.maxFPS) {
                    ForEach(Set(Array(stride(from: 5, through: 60, by: 5)) + [fps]).sorted(), id: \.self) {
                        Text("\($0) fps").tag($0)
                    }
                }
                Picker("动态范围", selection: Binding(
                    get: { controller.config.instances[index].capture.dynamicRange ?? .sdr },
                    set: { controller.config.instances[index].capture.dynamicRange = $0 }
                )) {
                    Text(CaptureDynamicRangeMode.sdr.displayName).tag(CaptureDynamicRangeMode.sdr)
                    Text(CaptureDynamicRangeMode.automatic.displayName).tag(CaptureDynamicRangeMode.automatic)
                    if ScreenCaptureManager.supportsHDRCapture || controller.config.instances[index].capture.dynamicRange == .hdrPQ {
                        Text(CaptureDynamicRangeMode.hdrPQ.displayName).tag(CaptureDynamicRangeMode.hdrPQ)
                    }
                }
                if controller.config.instances[index].capture.dynamicRange == .hdrPQ {
                    Toggle("自适应 HDR 色调映射", isOn: Binding(
                        get: { controller.config.instances[index].capture.adaptiveHDR == true },
                        set: { controller.config.instances[index].capture.adaptiveHDR = $0 }
                    ))
                }
            }

            Section("画面范围") {
                Toggle("自动检测黑边", isOn: $controller.config.instances[index].capture.blackBorder.enabled)
                if controller.config.instances[index].capture.blackBorder.enabled {
                    DisclosureGroup("黑边参数") {
                        HStack {
                            let th = controller.config.instances[index].capture.blackBorder.threshold
                            let pct = Int((Double(th) / 255.0 * 100.0).rounded())
                            Text("黑边阈值 \(th) (\(pct)%)")
                                .frame(width: 118, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(controller.config.instances[index].capture.blackBorder.threshold) },
                                    set: { controller.config.instances[index].capture.blackBorder.threshold = UInt8($0.rounded()) }
                                ),
                                in: 0...50,
                                step: 1
                            )
                            Button("恢复默认") {
                                controller.config.instances[index].capture.blackBorder = BlackBorderConfig()
                            }
                            .controlSize(.small)
                        }
                        HStack {
                            Stepper(
                                "确认帧数 \(controller.config.instances[index].capture.blackBorder.consistentFrameCount)",
                                value: $controller.config.instances[index].capture.blackBorder.consistentFrameCount,
                                in: 1...120
                            )
                            Stepper(
                                "容错帧数 \(controller.config.instances[index].capture.blackBorder.maxInconsistentCount)",
                                value: $controller.config.instances[index].capture.blackBorder.maxInconsistentCount,
                                in: 0...30
                            )
                        }
                    }
                }
                DisclosureGroup("光标与裁剪") {
                    Toggle("包含鼠标指针", isOn: $controller.config.instances[index].capture.showsCursor)
                    Text("手动裁剪（像素）").foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        labeledNumberField("上", value: $controller.config.instances[index].capture.crop.top, minValue: 0, maxValue: 2000, fieldWidth: 56)
                        labeledNumberField("下", value: $controller.config.instances[index].capture.crop.bottom, minValue: 0, maxValue: 2000, fieldWidth: 56)
                        labeledNumberField("左", value: $controller.config.instances[index].capture.crop.left, minValue: 0, maxValue: 2000, fieldWidth: 56)
                        labeledNumberField("右", value: $controller.config.instances[index].capture.crop.right, minValue: 0, maxValue: 2000, fieldWidth: 56)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Device controls

    private func outputSection(index: Int) -> some View {
        let inst = controller.config.instances[index]
        let st = controller.state(for: inst.id)
        let segments = st.wledInfo?.segments ?? []
        return DisclosureGroup("高级输出设置") {
            DisclosureGroup("输出分段") {
                if let profiles = inst.wled.segments, !profiles.isEmpty {
                    LabeledContent("多分段输出", value: profiles.map { "#\($0.id)" }.joined(separator: "、"))
                } else {
                    Picker("屏幕输出与特效分段", selection: $controller.config.instances[index].wled.segmentID) {
                        Text("整条灯带（特效使用分段 0）").tag(nil as Int?)
                        ForEach(segments) { seg in
                            Text("分段 \(seg.id) · \(seg.start)–\(seg.stop-1) · \(seg.length) 颗").tag(Optional(seg.id))
                        }
                        if let id = inst.wled.segmentID, !segments.contains(where: { $0.id == id }) {
                            Text("分段 \(id) · 等待设备确认").tag(Optional(id))
                        }
                    }
                }
                if inst.wled.segments?.isEmpty != false, let id = inst.wled.segmentID, let segment = segments.first(where: { $0.id == id }) {
                    Text("分段按物理地址输出。布局需对应 \(segment.length) 颗，当前为 \(inst.wled.layout.outputLEDCount) 颗。电源和硬件亮度仍作用于整台设备。")
                        .font(.caption).foregroundStyle(segment.length == inst.wled.layout.outputLEDCount ? Color.secondary : Color.orange)
                }
            }
            if st.wledInfo?.rgbw == true || inst.wled.rgbw == true {
                Toggle("RGBW 四通道输出", isOn: Binding(
                    get: { inst.wled.rgbw == true },
                    set: { controller.config.instances[index].wled.rgbw = $0 }
                ))
                if inst.wled.rgbw == true {
                    if st.wledInfo?.rgbw == false { Text("当前设备未报告 RGBW 支持。").foregroundStyle(.orange) }
                    sliderRow("白通道增益", value: Binding(
                        get: { inst.wled.whiteGain ?? 1 },
                        set: { controller.config.instances[index].wled.whiteGain = $0 }
                    ), range: 0...2, format: "%.2f")
                    sliderRow("提取白色", value: Binding(
                        get: { inst.wled.whiteMix ?? 1 },
                        set: { controller.config.instances[index].wled.whiteMix = $0 }
                    ), range: 0...1, format: "%.2f")
                }
            }
            OutputOptions(controller: controller, id: inst.id)
        }
    }

    private func deviceControls(index: Int) -> some View {
        let inst = controller.config.instances[index]
        let st = controller.state(for: inst.id)

        return Group {
            Section {
                HStack {
                    if inst.backendKind == .wled, let info = st.wledInfo {
                        Text("\(info.name) · v\(info.version) · \(info.ledCount) 颗灯珠")
                            .font(.caption)
                    } else if inst.backendKind == .hyperion, let info = st.hyperionInfo {
                        Text("Hyperion \(info.version ?? "-") · \(info.hostname ?? "-")")
                            .font(.caption)
                    } else {
                        Text("尚未读取设备信息")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    DeviceRefreshButton(controller: controller, id: inst.id)
                    Button("管理页", systemImage: "arrow.up.right.square") {
                        controller.openWebUI(for: inst.id)
                    }
                }
                if let err = st.lastError, !err.isEmpty {
                    Label(err, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if inst.isEnabled && inst.backendKind == .wled && st.needsWLEDLiveTakeover {
                    Text("请先停止其他实时控制器，再清除旧实时模式。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button("接管并启动") {
                        Task { await controller.takeOverWLEDAndStart(id: inst.id) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if inst.backendKind == .wled {
                outputSection(index: index)
            } else if let info = st.hyperionInfo {
                Section("Hyperion 组件开关") {
                    ForEach(info.components) { comp in
                        Toggle(comp.displayName, isOn: Binding(
                            get: { comp.enabled },
                            set: { val in
                                Task { await controller.setHyperionComponent(id: inst.id, component: comp.name, enabled: val) }
                            }
                        ))
                    }
                }
                Section("Hyperion 色彩校准") {
                    sliderRow(
                        "亮度 (%)",
                        value: Binding(
                            get: { Double(controller.hyperionAdjustmentDraft.brightness) },
                            set: { controller.hyperionAdjustmentDraft.brightness = Int($0.rounded()) }
                        ),
                        range: 0...100,
                        format: "%.0f"
                    )
                    sliderRow("Gamma R", value: $controller.hyperionAdjustmentDraft.gammaRed, range: 0.5...4.0, format: "%.2f")
                    sliderRow("Gamma G", value: $controller.hyperionAdjustmentDraft.gammaGreen, range: 0.5...4.0, format: "%.2f")
                    sliderRow("Gamma B", value: $controller.hyperionAdjustmentDraft.gammaBlue, range: 0.5...4.0, format: "%.2f")
                    sliderRow("饱和度", value: $controller.hyperionAdjustmentDraft.saturationGain, range: 0.0...3.0, format: "%.2f")
                    HStack {
                        Spacer()
                        Button("下发校准") {
                            let adj = controller.hyperionAdjustmentDraft
                            Task { await controller.applyHyperionAdjustment(id: inst.id, adjustment: adj) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }

    private func labeledPortField(_ title: String, value: Binding<UInt16>) -> some View {
        labeledNumberField(
            title,
            value: Binding(
                get: { Int(value.wrappedValue) },
                set: { value.wrappedValue = UInt16(max(1, min(65535, $0))) }
            ),
            minValue: 1,
            maxValue: 65535,
            fieldWidth: 68
        )
    }

    private func labeledNumberField(
        _ title: String,
        value: Binding<Int>,
        minValue: Int = 0,
        maxValue: Int = 4096,
        fieldWidth: CGFloat = 68
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            EditableIntField(value: value, minValue: minValue, maxValue: maxValue)
                .frame(width: fieldWidth, height: 22)
                .accessibilityLabel(title)
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        HStack {
            Text(title)
                .frame(width: 96, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue))
                .monospacedDigit()
                .frame(minWidth: 44, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// 点选屏幕上的位置，将第一颗未屏蔽的灯珠对齐到该位置。
struct LEDLayoutPreview: View {
    @Environment(\.windowMotion) private var motion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let layout: WLEDLayoutConfig
    let positions: [WLEDDDPProtocol.LEDPosition]
    let physIndices: [Int]
    let isLocating: Bool
    var isCornerWizard: Bool = false
    var cursorIndex: Int = 0
    let onSelectStartBaseIndex: (Int) -> Void

    var body: some View {
        GeometryReader { geo in
            let padX: CGFloat = 34
            let padY: CGFloat = 21
            let rectW = max(80, geo.size.width - padX * 2)
            let rectH = max(56, geo.size.height - padY * 2)
            let x0 = padX
            let y0 = padY
            let spacing = min(rectW / CGFloat(max(1, layout.topCount, layout.bottomCount)),
                              rectH / CGFloat(max(1, layout.leftCount, layout.rightCount)))
            let dotSize = min(7.0, max(2.0, spacing * 0.78))

            ZStack {
                // 屏幕框
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor), lineWidth: 1.5))
                    .frame(width: rectW, height: rectH)
                    .position(x: x0 + rectW / 2, y: y0 + rectH / 2)

                // 四边数量标注
                Text("上 \(layout.topCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .position(x: x0 + rectW / 2, y: y0 - 14)
                Text("下 \(layout.bottomCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .position(x: x0 + rectW / 2, y: y0 + rectH + 14)
                Text("左 \(layout.leftCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .position(x: x0 - 20, y: y0 + rectH / 2)
                Text("右 \(layout.rightCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .position(x: x0 + rectW + 20, y: y0 + rectH / 2)

                VStack(spacing: 5) {
                    if let start = positions.first, !physIndices.isEmpty, !isCornerWizard {
                        Label("起点在\(start.screenDescription)", systemImage: "location.fill")
                            .font(.headline)
                            .contentTransition(.numericText(value: Double(start.indexInEdge)))
                            .feedback(for: start.screenDescription)
                    }
                    Text(statusHint)
                        .font(.callout)
                        .foregroundStyle(isLocating ? .orange : .secondary)
                }
                .position(x: x0 + rectW / 2, y: y0 + rectH / 2)

                // 逐颗可点击灯珠
                ForEach(Array(positions.enumerated()), id: \.element.baseIndex) { orderIdx, pos in
                    let pt = CGPoint(
                        x: x0 + CGFloat(pos.x) * rectW,
                        y: y0 + CGFloat(pos.y) * rectH
                    )
                    let isStart = orderIdx == 0 && !physIndices.isEmpty && !isCornerWizard
                    let physIdx = orderIdx < physIndices.count ? physIndices[orderIdx] : nil
                    let isCursor = isCornerWizard && physIdx == cursorIndex
                    let isUnmapped = physIdx == nil
                    let isBoundary = pos.edgeCount >= 2 && (pos.indexInEdge == 0 || pos.indexInEdge == pos.edgeCount - 1)
                    let size: CGFloat = isCursor ? 14 : (isStart ? 13 : (isBoundary ? 8.5 : dotSize))

                    let horizontal = pos.edge == .top || pos.edge == .bottom
                    let slot = (horizontal ? rectW : rectH) / CGFloat(max(1, pos.edgeCount))
                    Button {
                        onSelectStartBaseIndex(pos.baseIndex)
                    } label: {
                        Circle()
                            .fill(dotColor(pos: pos, isCursor: isCursor, isBlacklisted: isUnmapped))
                            .frame(width: size, height: size)
                            .overlay(
                                Circle()
                                    .stroke(
                                        isCursor ? Color.primary : (isStart ? Color.white : Color.clear),
                                        lineWidth: (isCursor || isStart) ? 1.8 : 0
                                    )
                            )
                            .overlay {
                                if isStart || isCursor {
                                    Circle().strokeBorder(Color.primary, lineWidth: 1)
                                        .padding(-2)
                                        .transition(.opacity)
                                }
                            }
                            .animation(motion ? .easeOut(duration: 0.16) : nil, value: isStart || isCursor)
                            .frame(width: horizontal ? min(22, slot) : 18, height: horizontal ? 18 : min(22, slot))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .allowsHitTesting(!isCornerWizard && !physIndices.isEmpty)
                    .accessibilityHidden(isCornerWizard || physIndices.isEmpty)
                    .accessibilityLabel("\(pos.screenDescription)，设为起点")
                    .accessibilityAddTraits(isStart ? .isSelected : [])
                    .help(isCornerWizard ? "请使用四角向导定位" : "将起点移到\(pos.screenDescription)")
                    .position(pt)
                    .zIndex(isStart || isCursor ? 1 : 0)
                }
            }
        }
    }

    private var statusHint: String {
        if isCornerWizard {
            return "四角向导 · 白灯编号 #\(cursorIndex)"
        }
        if positions.isEmpty { return "还没有灯珠" }
        if physIndices.isEmpty { return "没有可用灯珠，请检查屏蔽范围" }
        if isLocating { return "找到闪白的灯珠，点按图中对应的圆点" }
        return "点按圆点，标记第一颗有效灯珠的位置"
    }

    private func edgeColor(_ edge: WLEDDDPProtocol.Edge) -> Color {
        switch edge {
        case .top: return .red
        case .right: return .green
        case .bottom: return .blue
        case .left: return .yellow
        }
    }

    private func dotColor(pos: WLEDDDPProtocol.LEDPosition, isCursor: Bool, isBlacklisted: Bool) -> Color {
        if isCursor { return .white }
        if isBlacklisted { return reduceTransparency ? Color(nsColor: .disabledControlTextColor) : Color.secondary.opacity(0.18) }
        return edgeColor(pos.edge)
    }
}

/// 添加 WLED 实例弹窗：同时支持局域网自动扫描（mDNS + 网段探测）与手动 IP 添加。
struct AddWLEDInstanceSheet: View {
    @ObservedObject var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("添加 WLED 灯带")
                    .font(.headline)
                Spacer()
                Button {
                    controller.startWLEDScan()
                } label: {
                    Label(controller.isScanningWLED ? "扫描中…" : (controller.hasStartedWLEDScan ? "重新扫描" : "扫描"),
                          systemImage: "dot.radiowaves.left.and.right")
                }
                .controlSize(.small)
                .disabled(controller.isScanningWLED)
            }

            VStack(alignment: .leading, spacing: 8) {
                if controller.hasStartedWLEDScan || !controller.discoveredWLEDDevices.isEmpty {
                    HStack(spacing: 6) {
                        Text("局域网设备")
                            .font(.subheadline.weight(.medium))
                        if controller.isScanningWLED {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Spacer()
                        if !controller.discoveredWLEDDevices.isEmpty {
                            Text("发现 \(controller.discoveredWLEDDevices.count) 台")
                                .contentTransition(.numericText())
                                .feedback(for: controller.discoveredWLEDDevices.count)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if controller.discoveredWLEDDevices.isEmpty {
                        Text(controller.isScanningWLED
                             ? "正在搜索局域网中的 WLED…"
                             : "未发现 WLED。请检查设备与 Mac 是否在同一局域网，或在下方手动添加。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 108, alignment: .center)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    } else {
                        List(controller.discoveredWLEDDevices) { device in
                            let exists = controller.existingWLEDInstance(host: device.host, ddpPort: device.ddpPort) != nil
                            HStack(spacing: 10) {
                                Image(systemName: "light.strip.2")
                                    .foregroundStyle(exists ? Color.secondary : Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(device.name)
                                            .lineLimit(1).truncationMode(.middle).help(device.name)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(exists ? .secondary : .primary)
                                        if exists {
                                            Label("已添加", systemImage: "checkmark.circle")
                                                .fixedSize()
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text("\(device.host)  ·  \(device.ledCount > 0 ? "\(device.ledCount) 颗灯珠" : "灯珠未知")  ·  v\(device.version)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if !exists {
                                    Button("添加") {
                                        controller.addWLEDInstance(from: device)
                                    }
                                    .controlSize(.small)
                                    .buttonStyle(.borderedProminent)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listStyle(.inset)
                        .frame(height: 150)
                    }
                    Divider()
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("手动添加")
                    .font(.subheadline.weight(.medium))

                HStack(spacing: 10) {
                    TextField("IP 地址或域名", text: $controller.manualWLEDHost,
                              prompt: Text("例如 192.168.1.50 或 wled.local"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    Button("测试连接") {
                        controller.probeManualWLED()
                    }
                    .controlSize(.small)
                    .disabled(controller.isProbingManualWLED || controller.manualWLEDHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: 16) {
                    HStack(spacing: 6) {
                        Text("DDP 端口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        EditableIntField(
                            value: Binding(
                                get: { Int(controller.manualWLEDDDPPort) },
                                set: { controller.manualWLEDDDPPort = UInt16(max(1, min(65535, $0))) }
                            ),
                            minValue: 1,
                            maxValue: 65535
                        )
                        .frame(width: 68, height: 22)
                    }
                    HStack(spacing: 6) {
                        Text("HTTP 端口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        EditableIntField(
                            value: Binding(
                                get: { Int(controller.manualWLEDHTTPPort) },
                                set: { controller.manualWLEDHTTPPort = UInt16(max(1, min(65535, $0))) }
                            ),
                            minValue: 1,
                            maxValue: 65535
                        )
                        .frame(width: 68, height: 22)
                    }
                    Spacer()
                }

                let trimmedManualHost = controller.manualWLEDHost.trimmingCharacters(in: .whitespacesAndNewlines)
                let duplicateInstance = controller.existingWLEDInstance(host: trimmedManualHost, ddpPort: controller.manualWLEDDDPPort)

                if let dup = duplicateInstance {
                    Text("已添加「\(dup.name)」（\(trimmedManualHost):\(controller.manualWLEDDDPPort)）。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if controller.isProbingManualWLED {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在检测 WLED 设备…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let err = controller.manualWLEDError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if let info = controller.manualWLEDProbeResult {
                    Text("已连接：\(info.name)（\(info.ledCount) 颗灯珠 · v\(info.version)）")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            HStack {
                Button("取消") {
                    controller.dismissAddWLEDSheet()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(controller.config.instances.isEmpty && controller.manualWLEDProbeResult == nil ? "测试并添加" : "添加设备") {
                    controller.addManualWLEDInstance()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    controller.isProbingManualWLED || controller.manualWLEDHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || controller.existingWLEDInstance(host: controller.manualWLEDHost, ddpPort: controller.manualWLEDDDPPort) != nil
                )
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

/// 实例重命名弹窗
struct RenameInstanceSheet: View {
    @ObservedObject var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("重命名设备")
                .font(.headline)

            TextField("请输入新的设备名称", text: $controller.renameDraft)
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("取消") {
                    controller.cancelRenameInstance()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    controller.commitRenameInstance()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(controller.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 340)
    }
}
