import SwiftUI
import AppKit
import UniformTypeIdentifiers
import HyperionCore

struct SettingsView: View {
    @ObservedObject var controller: AppController

    private struct TabItem: Identifiable {
        let id: Int
        let title: String
        let icon: String
    }

    private func tabs(for kind: OutputBackendKind) -> [TabItem] {
        if kind == .wled {
            return [
                TabItem(id: 0, title: "实例与连接", icon: "network"),
                TabItem(id: 1, title: "灯珠布局", icon: "light.strip.2"),
                TabItem(id: 2, title: "校色与平滑", icon: "paintpalette"),
                TabItem(id: 3, title: "采集与黑边", icon: "display"),
                TabItem(id: 4, title: "设备与特效", icon: "sparkles")
            ]
        }
        return [
            TabItem(id: 0, title: "实例与连接", icon: "network"),
            TabItem(id: 3, title: "采集与黑边", icon: "display"),
            TabItem(id: 4, title: "设备与特效", icon: "sparkles")
        ]
    }

    var body: some View {
        Group {
            if let idx = controller.selectedInstanceIndex {
                let kind = controller.config.instances[idx].backendKind
                let availableTabs = tabs(for: kind)
                let activeTab = availableTabs.contains(where: { $0.id == controller.selectedSettingsTab })
                    ? controller.selectedSettingsTab
                    : 0

                Group {
                    switch activeTab {
                    case 0: connectionTab(index: idx)
                    case 1: layoutTab(index: idx)
                    case 2: colorAndSmoothingTab(index: idx)
                    case 3: captureTab(index: idx)
                    case 4: deviceControlTab(index: idx)
                    default: connectionTab(index: idx)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Picker("设置分类", selection: Binding(
                            get: { activeTab },
                            set: { controller.selectedSettingsTab = $0 }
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
            } else {
                welcomeForm
            }
        }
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
                Button("去授权…") {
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
                    Button("使用 Hyperion.ng…") { controller.addInstance(kind: .hyperion) }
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
                Text("请在「灯珠布局」核对四边数量和起点。同步默认跟随主显示器，可在「采集与黑边」中调整。")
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
                .buttonStyle(.borderedProminent)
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

    // MARK: - Tab 1: Connection (Instance List + Details)

    private func connectionTab(index: Int) -> some View {
        let selectedInst = controller.config.instances[index]
        let selectedID = selectedInst.id
        let canDelete = controller.config.instances.count > 1

        return Form {
            if controller.config.needsSetup { firstSyncSection(selectedInst) }
            Section("输出实例（共 \(controller.config.instances.count) 个）") {
                ForEach(controller.config.instances) { inst in
                    let isSelected = inst.id == selectedID
                    let rt = controller.state(for: inst.id)
                    let hostText = inst.backendKind == .wled
                        ? "\(inst.wled.host):\(inst.wled.ddpPort)"
                        : "\(inst.hyperion.host):\(inst.hyperion.flatBufferPort)"

                    HStack(spacing: 10) {
                        Toggle("启用 \(inst.name)", isOn: Binding(
                            get: { controller.config.instances.first(where: { $0.id == inst.id })?.isEnabled ?? false },
                            set: { val in controller.setInstanceEnabled(id: inst.id, enabled: val) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.checkbox)

                        Button {
                            controller.config.selectedInstanceID = inst.id
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(instanceStatusColor(rt.status))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(inst.name)
                                        .font(.body.weight(isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(inst.backendKind.shortName)
                                        Text(hostText).monospacedDigit().lineLimit(1)
                                        if let count = rt.wledInfo?.ledCount, count > 0 {
                                            Text("· \(count) 颗灯珠")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isSelected {
                                    Label("当前编辑", systemImage: "checkmark.circle.fill")
                                        .font(.callout)
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])

                        Button {
                            controller.beginRenameInstance(inst)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("重命名实例")

                        Button(role: .destructive) {
                            controller.removeInstance(id: inst.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .disabled(!canDelete)
                        .help("删除实例")
                    }
                    .padding(.vertical, 3)
                }

                HStack(spacing: 8) {
                    Button {
                        controller.presentAddWLEDSheet(autoScan: true)
                    } label: {
                        Label("扫描 / 添加 WLED", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)

                    Menu("更多") {
                        Button("通过 IP 添加 WLED") {
                            controller.presentAddWLEDSheet(autoScan: false)
                        }
                        Button("新增 Hyperion.ng 实例") {
                            controller.addInstance(kind: .hyperion)
                        }
                        Divider()
                        Button("复制当前实例") {
                            controller.duplicateSelectedInstance()
                        }
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .controlSize(.small)

                    Spacer()
                }
            }

            Section("实例基本信息") {
                TextField("实例名称", text: instanceBinding(selectedID, \.name, fallback: selectedInst.name))
                Picker("输出后端", selection: instanceBinding(selectedID, \.backendKind, fallback: selectedInst.backendKind)) {
                    ForEach(OutputBackendKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                Picker("菜单栏图标样式", selection: $controller.config.menuBarIconStyle) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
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

            Section("电源管理") {
                Toggle("启动 App 时自动开启流光溢彩", isOn: $controller.config.autoStartCaptureOnLaunch)
                Picker("停止同步时", selection: $controller.config.powerPolicy.onStop) {
                    ForEach(WLEDReleasePower.allCases) { action in Text(action.displayName).tag(action) }
                }
                Picker("退出 App 时", selection: $controller.config.powerPolicy.onQuit) {
                    ForEach(WLEDReleasePower.allCases) { action in Text(action.displayName).tag(action) }
                }
                Toggle("Mac 锁屏时暂停同步并关灯", isOn: $controller.config.powerPolicy.suspendOnLock)
                Toggle("显示器熄屏时暂停同步并关灯", isOn: $controller.config.powerPolicy.suspendOnDisplaySleep)
                Toggle("系统休眠时暂停同步并关灯", isOn: $controller.config.powerPolicy.suspendOnSystemSleep)
                Toggle("解锁或实际操作后自动恢复", isOn: $controller.config.powerPolicy.resumeAfterWake)
                Text("仅对 WGlow 直接接管的 WLED 管理电源。Hyperion / HyperHDR 后端仅释放当前输入优先级；通知点亮屏幕不会单独触发恢复。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if selectedInst.backendKind == .wled {
                Section("WLED 连接参数（推荐低延迟模式）") {
                    TextField("WLED 主机 IP / 域名", text: instanceBinding(selectedID, \.wled.host, fallback: selectedInst.wled.host))
                    HStack(spacing: 16) {
                        labeledPortField("DDP UDP 端口（默认 4048）", value: instanceBinding(selectedID, \.wled.ddpPort, fallback: selectedInst.wled.ddpPort))
                        labeledPortField("HTTP 端口（默认 80）", value: instanceBinding(selectedID, \.wled.httpPort, fallback: selectedInst.wled.httpPort))
                    }
                }
            } else {
                Section("Hyperion.ng 连接参数") {
                    TextField("主机地址", text: instanceBinding(selectedID, \.hyperion.host, fallback: selectedInst.hyperion.host))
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

            Section("配置备份与迁移") {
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

                    if let msg = controller.configBackupMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(controller.configBackupIsError ? .red : .green)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Text("将全部实例、灯珠布局、起止黑名单、校色与黑边参数导出为 JSON 文件，重装后可直接导入恢复。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("故障排查") {
                Button("导出脱敏诊断…") { controller.exportDiagnostics() }
                Text("包含本次运行的连接、重试、信号源事件和性能数据。不会导出画面、设备名称或网络地址。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack {
                Button("测试并读取设备信息") {
                    let id = controller.config.instances[index].id
                    Task { await controller.refreshDeviceInfo(for: id) }
                }
                Spacer()
                Button("应用并重启采集") {
                    Task {
                        if controller.isCapturing {
                            await controller.restartCapture()
                        } else {
                            await controller.startCapture()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
    }

    private func presentExportConfigPanel() {
        let panel = NSSavePanel()
        panel.title = "导出 WGlow 配置"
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
        let totalLEDs = max(1, layout.totalLEDs)
        let isLocatingEdges = controller.locatingInstanceID == instID && controller.locatorMode == .edges
        let isCornerWizard = controller.locatingInstanceID == instID && controller.locatorMode == .cornerWizard
        let ringCount = controller.cornerWizardRingCount(for: layout)

        return Form {
            Section("点击画面上的任意灯珠设置起始位置（映射 \(layout.totalLEDs) 颗 · 硬件 \(layout.outputLEDCount) 颗 · 偏移 \(layout.normalizedStartOffset)）") {
                LEDLayoutPreview(
                    layout: layout,
                    isLocating: isLocatingEdges || isCornerWizard,
                    isCornerWizard: isCornerWizard,
                    cursorIndex: controller.cornerWizardCursor
                ) { newBaseIndex in
                    controller.config.instances[index].wled.layout.startOffset = newBaseIndex
                }
                .frame(height: 190)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)

                HStack(spacing: 10) {
                    legendDot(.red, text: "上")
                    legendDot(.green, text: "右")
                    legendDot(.blue, text: "下")
                    legendDot(.yellow, text: "左")
                    legendDot(.white, text: "#0 闪白", bordered: true)
                    Spacer()
                    Button(isCornerWizard ? "退出向导" : "四角向导") {
                        controller.toggleCornerWizard(for: instID)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .tint(isCornerWizard ? .orange : .accentColor)
                    Button(isLocatingEdges ? "停止定位" : "四边分色定位") {
                        controller.toggleStartLEDLocator(for: instID)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(isLocatingEdges ? .orange : .accentColor)
                }

                if isCornerWizard {
                    cornerWizardPanel(instID: instID, layout: layout, ringCount: ringCount)
                }

                HStack(spacing: 8) {
                    Text("起始偏移")
                        .frame(width: 60, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(controller.config.instances[index].wled.layout.normalizedStartOffset) },
                            set: { controller.config.instances[index].wled.layout.startOffset = Int($0.rounded()) }
                        ),
                        in: 0...Double(max(0, totalLEDs - 1)),
                        step: 1
                    )
                    Stepper(
                        "\(layout.normalizedStartOffset)",
                        value: Binding(
                            get: { controller.config.instances[index].wled.layout.normalizedStartOffset },
                            set: { val in
                                let wrapped = ((val % totalLEDs) + totalLEDs) % totalLEDs
                                controller.config.instances[index].wled.layout.startOffset = wrapped
                            }
                        ),
                        in: -1...totalLEDs
                    )
                    .frame(width: 78)
                    Button("归零") {
                        controller.config.instances[index].wled.layout.startOffset = 0
                    }
                    .controlSize(.small)
                    .disabled(layout.normalizedStartOffset == 0)
                }

                if reportedLEDs > 0 && reportedLEDs != layout.outputLEDCount {
                    Text("提示：WLED 设备上报灯珠数为 \(reportedLEDs) 颗，当前硬件输出灯珠数为 \(layout.outputLEDCount) 颗，请核对。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("四边灯珠数量与走向（修改即时生效）") {
                HStack(spacing: 16) {
                    labeledNumberField("上 (Top)", value: $controller.config.instances[index].wled.layout.topCount)
                    labeledNumberField("下 (Bottom)", value: $controller.config.instances[index].wled.layout.bottomCount)
                }
                HStack(spacing: 16) {
                    labeledNumberField("左 (Left)", value: $controller.config.instances[index].wled.layout.leftCount)
                    labeledNumberField("右 (Right)", value: $controller.config.instances[index].wled.layout.rightCount)
                }
                Picker("基准起点角落", selection: Binding(
                    get: { controller.config.instances[index].wled.layout.startCorner },
                    set: {
                        controller.config.instances[index].wled.layout.startCorner = $0
                        controller.config.instances[index].wled.layout.startOffset = 0
                    }
                )) {
                    ForEach(WLEDStartCorner.allCases) { corner in
                        Text(corner.displayName).tag(corner)
                    }
                }
                Toggle("顺时针走向", isOn: $controller.config.instances[index].wled.layout.clockwise)
                sliderRow("水平深度(上下)", value: $controller.config.instances[index].wled.layout.hDepthRatio, range: 0.02...0.30, format: "%.2f")
                sliderRow("垂直深度(左右)", value: $controller.config.instances[index].wled.layout.vDepthRatio, range: 0.02...0.30, format: "%.2f")
            }

            Section("硬件灯珠数与屏蔽范围") {
                HStack(spacing: 12) {
                    labeledNumberField("硬件总数", value: $controller.config.instances[index].wled.layout.hardwareLEDCount)
                    labeledNumberField("黑名单起始", value: $controller.config.instances[index].wled.layout.blacklistStart)
                    labeledNumberField("黑名单数量", value: $controller.config.instances[index].wled.layout.blacklistCount)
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
                Text(layout.mappingSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
                Text("游标灯珠")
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
                Stepper(
                    "\(clampedCursor)",
                    value: Binding(
                        get: { clampedCursor },
                        set: { controller.cornerWizardCursor = max(0, min(maxIdx, $0)) }
                    ),
                    in: 0...maxIdx
                )
                .frame(width: 78)
                Text("/ \(maxIdx)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Text("有效范围(可选)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let startLabel = controller.cornerWizardActiveStart.map { "起点: \($0)" } ?? "起点(可选)"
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

                let endLabel = controller.cornerWizardActiveEnd.map { "终点: \($0)" } ?? "终点(可选)"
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
                        Text("\(calc.clockwise ? "顺时针" : "逆时针") · 上\(calc.topCount)/右\(calc.rightCount)/下\(calc.bottomCount)/左\(calc.leftCount) · 偏移 \(calc.startOffset)\(blText)")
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
                    Text("记录四角自动识别多余灯珠；也可用上方「起点 / 终点」手动限定有效范围（0..\(maxIdx)）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("重置") {
                    controller.resetCornerWizard()
                }
                .controlSize(.small)
                .disabled(controller.cornerWizardCorners.isEmpty && controller.cornerWizardActiveStart == nil && controller.cornerWizardActiveEnd == nil)
                Button("应用并四边预览") {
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
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func legendDot(_ color: Color, text: String, bordered: Bool = false) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .overlay(Circle().stroke(bordered ? Color.secondary.opacity(0.7) : Color.clear, lineWidth: 1))
                .frame(width: 8, height: 8)
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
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
        return Section("浮点校色与 3D LUT") {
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
            Text("支持 2–65 阶（最大 16 MiB） RGB 三维查找表，应用于每颗灯珠的取色结果。HDR、RGBW 或加载 LUT 时自动使用浮点处理。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func colorAndSmoothingTab(index: Int) -> some View {
        Form {
            precisionSection(index: index)
            Section("色彩校准（修改即时生效）") {
                Picker("区域取色", selection: Binding(
                    get: { controller.config.instances[index].calibration.samplingMode ?? .mean },
                    set: { controller.config.instances[index].calibration.samplingMode = $0 }
                )) {
                    ForEach(ColorSamplingMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Text("线性光平均按 sRGB 解码后取色；均方根平均突出亮部。两者均不等同于原生 HDR 采集。")
                    .font(.caption).foregroundStyle(.secondary)
                sliderRow("亮度", value: $controller.config.instances[index].calibration.brightness, range: 0.05...1.0, format: "%.2f")
                sliderRow("饱和度", value: $controller.config.instances[index].calibration.saturation, range: 0.0...2.5, format: "%.2f")
                sliderRow("Gamma R", value: $controller.config.instances[index].calibration.gammaRed, range: 0.5...4.0, format: "%.2f")
                sliderRow("Gamma G", value: $controller.config.instances[index].calibration.gammaGreen, range: 0.5...4.0, format: "%.2f")
                sliderRow("Gamma B", value: $controller.config.instances[index].calibration.gammaBlue, range: 0.5...4.0, format: "%.2f")
                sliderRow("白平衡 R", value: $controller.config.instances[index].calibration.gainRed, range: 0.2...1.5, format: "%.2f")
                sliderRow("白平衡 G", value: $controller.config.instances[index].calibration.gainGreen, range: 0.2...1.5, format: "%.2f")
                sliderRow("白平衡 B", value: $controller.config.instances[index].calibration.gainBlue, range: 0.2...1.5, format: "%.2f")
                HStack {
                    Text("暗部阈值: \(controller.config.instances[index].calibration.blackThreshold)")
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

            Section("时间无关平滑引擎") {
                Toggle("启用平滑过渡", isOn: $controller.config.instances[index].smoothing.enabled)
                if controller.config.instances[index].smoothing.enabled {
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
                    sliderRow("过渡时间(ms)", value: $controller.config.instances[index].smoothing.timeMs, range: 20...600, format: "%.0f")
                    sliderRow("输出频率(Hz)", value: $controller.config.instances[index].smoothing.updateFrequencyHz, range: 15...90, format: "%.0f")
                }
                HStack {
                    Text("归零阈值: \(controller.config.instances[index].smoothing.minOutputValue)")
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
        .formStyle(.grouped)
    }

    // MARK: - Tab 4: Capture & BlackBorder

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
                let fallback = capture.displayUUID == nil && controller.displays.count == 1
                if !controller.hasPermission {
                    Text("等待屏幕录制授权").tag("missing")
                } else if controller.displays.isEmpty {
                    Text("等待系统提供显示器列表").tag("missing")
                } else {
                    Text(fallback ? "旧编号（单屏时跟随主屏）" : "已选显示器未连接").tag("missing")
                }
            }
            ForEach(controller.displays) { d in
                Text(d.displayName).tag(String(d.id))
            }
        }
    }

    private func captureTab(index: Int) -> some View {
        Form {
            Section("ScreenCaptureKit 采集（同参数多实例共享同一路流）") {
                HStack {
                    displayPicker(index: index)
                    Button("刷新") {
                        Task { await controller.refreshDisplays() }
                    }
                }

                HStack(spacing: 16) {
                    labeledNumberField("目标宽", value: $controller.config.instances[index].capture.targetWidth, minValue: 16, maxValue: 640)
                    labeledNumberField("目标高", value: $controller.config.instances[index].capture.targetHeight, minValue: 9, maxValue: 360)
                    Stepper("FPS: \(controller.config.instances[index].capture.maxFPS)", value: $controller.config.instances[index].capture.maxFPS, in: 5...60, step: 5)
                }
                Picker("采集动态范围", selection: Binding(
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
                Text("自动模式依据画面高光切换映射曲线。HDR 需要 Apple Silicon 和 macOS 15 或更高版本，自动模式在不支持时使用 SDR。修改后重启采集。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("采集鼠标光标", isOn: $controller.config.instances[index].capture.showsCursor)
            }

            Section("黑边检测（多帧防抖）与 GPU 硬件裁剪") {
                Toggle("启用黑边检测", isOn: $controller.config.instances[index].capture.blackBorder.enabled)
                if controller.config.instances[index].capture.blackBorder.enabled {
                    HStack {
                        let th = controller.config.instances[index].capture.blackBorder.threshold
                        let pct = Int((Double(th) / 255.0 * 100.0).rounded())
                        Text("黑边阈值: \(th) (\(pct)%)")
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
                            "确认帧数: \(controller.config.instances[index].capture.blackBorder.consistentFrameCount)",
                            value: $controller.config.instances[index].capture.blackBorder.consistentFrameCount,
                            in: 1...120
                        )
                        Stepper(
                            "宽容帧数: \(controller.config.instances[index].capture.blackBorder.maxInconsistentCount)",
                            value: $controller.config.instances[index].capture.blackBorder.maxInconsistentCount,
                            in: 0...30
                        )
                    }
                    Text("默认 13（约 5%）与 Hyperion.ng 一致，自动适配桌面、暗场保持及带字幕电影。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 12) {
                    labeledNumberField("上裁剪(px)", value: $controller.config.instances[index].capture.crop.top, minValue: 0, maxValue: 2000, fieldWidth: 56)
                    labeledNumberField("下裁剪(px)", value: $controller.config.instances[index].capture.crop.bottom, minValue: 0, maxValue: 2000, fieldWidth: 56)
                    labeledNumberField("左裁剪(px)", value: $controller.config.instances[index].capture.crop.left, minValue: 0, maxValue: 2000, fieldWidth: 56)
                    labeledNumberField("右裁剪(px)", value: $controller.config.instances[index].capture.crop.right, minValue: 0, maxValue: 2000, fieldWidth: 56)
                }
                Text("手动裁剪会先移除指定边缘，再对剩余画面取色。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("系统权限与登录项") {
                HStack {
                    Text(controller.hasPermission ? "屏幕录制权限：已授权" : "屏幕录制权限：未授权")
                        .foregroundStyle(controller.hasPermission ? .green : .orange)
                    Spacer()
                    Button("打开系统设置") {
                        controller.requestPermissionAndOpenSettings()
                    }
                }
                Toggle("登录时自动打开 WGlow", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.applyLaunchAtLogin($0) }
                ))
                .disabled(!LaunchAtLoginManager.isBundledApp)
            }

            HStack {
                Spacer()
                if controller.isCapturing {
                    Button("应用设置并重启采集") {
                        Task { await controller.restartCapture() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 5: Device & Effects (WLED JSON API / Hyperion JSON-RPC)

    private func outputSection(index: Int) -> some View {
        let inst = controller.config.instances[index]
        let st = controller.state(for: inst.id)
        let segments = st.wledInfo?.segments ?? []
        return Section("输出与时钟") {
            LabeledContent("当前信号源", value: controller.activeSource(for: inst.id).rawValue)
            if let median = st.latencyMedianMs, let p95 = st.latencyP95Ms {
                LabeledContent("采集回调到本机发送完成", value: String(format: "中位 %.1f ms · P95 %.1f ms", median, p95))
            }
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
            Stepper("发送延迟 \(inst.wled.delayMs ?? 0) ms", value: Binding(
                get: { inst.wled.delayMs ?? 0 },
                set: { controller.config.instances[index].wled.delayMs = $0 }
            ), in: 0...500)
            Text("多台 WLED 自动共用输出时钟。为较快的灯带增加延迟以对齐较慢的设备。修改分段、通道或延迟后重启采集。")
                .font(.caption).foregroundStyle(.secondary)
            if controller.isCapturing {
                Button("应用设置并重启采集") { Task { await controller.restartCapture() } }
            }
        }
    }

    private func deviceControlTab(index: Int) -> some View {
        let inst = controller.config.instances[index]
        let st = controller.state(for: inst.id)

        return Form {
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
                    Button("刷新") {
                        Task { await controller.refreshDeviceInfo(for: inst.id) }
                    }
                    Button("打开设备管理页") {
                        controller.openWebUI(for: inst.id)
                    }
                }
                if let err = st.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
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
                OutputOptions(controller: controller, id: inst.id)
                if let info = st.wledInfo {
                    Section("WLED 硬件控制") {
                        HStack {
                            Button(info.isOn ? "关闭灯带" : "打开灯带") {
                                Task { await controller.setWLEDPower(id: inst.id, on: !info.isOn) }
                            }
                            Button("恢复实时流光溢彩") {
                                Task { await controller.resumeLiveStream(id: inst.id) }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        HStack {
                            Text("硬件亮度: \(info.brightness)")
                                .frame(width: 96, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(info.brightness) },
                                    set: { val in
                                        Task { await controller.setWLEDBrightness(id: inst.id, brightness: Int(val.rounded())) }
                                    }
                                ),
                                in: 1...255,
                                step: 1
                            )
                        }
                    }

                    if !info.effects.isEmpty {
                        WLEDEffectSection(info: info, manual: st.isPausedForOverride) { effectID in
                            Task { await controller.triggerWLEDEffect(id: inst.id, effectID: effectID) }
                        }
                        .id(inst.id)
                    }
                }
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
        .formStyle(.grouped)
        .task(id: inst.id) {
            guard inst.backendKind == .wled, st.wledInfo == nil, !controller.captureRequested,
                  WLEDServerConfig.isValidHost(inst.wled.host) else { return }
            await controller.refreshDeviceInfo(for: inst.id)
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
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        HStack {
            Text(title)
                .frame(width: 96, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue))
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
        }
    }
}

/// 可彻底清空并重新输入的原生整数输入框（修复 SwiftUI `TextField(value:format:.number)` 无法删空最后一位的问题）。
private struct EditableIntField: NSViewRepresentable {
    @Binding var value: Int
    var minValue: Int = 0
    var maxValue: Int = 4096

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let tf = NSTextField()
        tf.alignment = .right
        tf.bezelStyle = .roundedBezel
        tf.isBezeled = true
        tf.isEditable = true
        tf.isSelectable = true
        tf.focusRingType = .default
        tf.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        tf.stringValue = String(value)
        tf.delegate = context.coordinator
        return tf
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        // 正在编辑时绝不强行覆盖文本，允许用户彻底清空后重新输入
        if nsView.currentEditor() == nil {
            let formatted = String(value)
            if nsView.stringValue != formatted {
                nsView.stringValue = formatted
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: EditableIntField

        init(_ parent: EditableIntField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            let raw = tf.stringValue
            // 仅保留数字（支持清空为空字符串）
            let filtered = raw.filter { $0.isNumber }
            if filtered != raw {
                tf.stringValue = filtered
            }
            if filtered.isEmpty {
                return
            }
            if let parsed = Int(filtered) {
                let clamped = max(parent.minValue, min(parent.maxValue, parsed))
                if parent.value != clamped {
                    parent.value = clamped
                }
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            let filtered = tf.stringValue.filter { $0.isNumber }
            let finalValue: Int
            if let parsed = Int(filtered) {
                finalValue = max(parent.minValue, min(parent.maxValue, parsed))
            } else {
                finalValue = max(parent.minValue, min(parent.maxValue, parent.value))
            }
            parent.value = finalValue
            tf.stringValue = String(finalValue)
        }
    }
}

/// 交互式灯珠布局预览：绘制每颗灯珠的真实顺序与四边分色，支持点击任意灯珠直接设为 #0 起点。
struct LEDLayoutPreview: View {
    let layout: WLEDLayoutConfig
    let isLocating: Bool
    var isCornerWizard: Bool = false
    var cursorIndex: Int = 0
    let onSelectStartBaseIndex: (Int) -> Void

    var body: some View {
        let positions = WLEDDDPProtocol.orderedLEDPositions(layout: layout)
        let physIndices = WLEDDDPProtocol.activePhysicalIndices(layout: layout)
        GeometryReader { geo in
            let padX: CGFloat = 34
            let padY: CGFloat = 24
            let rectW = max(80, geo.size.width - padX * 2)
            let rectH = max(56, geo.size.height - padY * 2)
            let x0 = padX
            let y0 = padY
            let dotSize: CGFloat = positions.count > 140 ? 5.5 : 7.0

            ZStack {
                // 屏幕框
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.45), lineWidth: 1.5))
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

                // 中心状态说明
                VStack(spacing: 3) {
                    Text(layout.clockwise ? "↻ 顺时针" : "↺ 逆时针")
                        .font(.caption.weight(.semibold))
                    Text("起点：\(layout.startCorner.displayName)  ·  偏移 \(layout.normalizedStartOffset)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(statusHint)
                        .font(.caption2)
                        .foregroundStyle(isLocating ? .orange : .secondary)
                }
                .position(x: x0 + rectW / 2, y: y0 + rectH / 2)

                // 逐颗可点击灯珠
                ForEach(Array(positions.enumerated()), id: \.offset) { orderIdx, pos in
                    let pt = CGPoint(
                        x: x0 + CGFloat(pos.x) * rectW,
                        y: y0 + CGFloat(pos.y) * rectH
                    )
                    let isStart = orderIdx == 0
                    let physIdx = orderIdx < physIndices.count ? physIndices[orderIdx] : nil
                    let isCursor = isCornerWizard && physIdx == cursorIndex
                    let isUnmapped = physIdx == nil
                    let isBoundary = pos.edgeCount >= 2 && (pos.indexInEdge == 0 || pos.indexInEdge == pos.edgeCount - 1)
                    let size: CGFloat = isCursor ? 14 : (isStart ? 13 : (isBoundary ? 8.5 : dotSize))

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
                            .shadow(color: isCursor ? Color.white.opacity(0.9) : (isStart ? edgeColor(pos.edge).opacity(0.75) : .clear), radius: 4)
                            .contentShape(Circle().inset(by: -5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(physIdx.map { "物理灯珠 \($0)，设为起点" } ?? "未映射灯珠")
                    .accessibilityAddTraits(isStart ? .isSelected : [])
                        .help(physIdx.map { "物理 #\($0)（点击设为起点）" } ?? "未映射（黑名单或超出硬件总数）")
                        .position(pt)
                }
            }
        }
    }

    private var statusHint: String {
        if isCornerWizard {
            return "四角向导：灯带上白灯位于物理 #\(cursorIndex)"
        }
        if isLocating {
            return "四边分色定位中（上红 / 右绿 / 下蓝 / 左黄，#0 闪白）"
        }
        return "点击边框上的任意圆点切换 #0 起点"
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
        if isBlacklisted { return Color.secondary.opacity(0.18) }
        return edgeColor(pos.edge)
    }
}

/// 添加 WLED 实例弹窗：同时支持局域网自动扫描（mDNS + 网段探测）与手动 IP 添加。
struct AddWLEDInstanceSheet: View {
    @ObservedObject var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("添加 WLED 灯带实例")
                    .font(.headline)
                Spacer()
                Button {
                    controller.startWLEDScan()
                } label: {
                    Label(controller.isScanningWLED ? "扫描中…" : "重新扫描", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(controller.isScanningWLED)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("局域网发现的 WLED 设备")
                        .font(.subheadline.weight(.medium))
                    if controller.isScanningWLED {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Spacer()
                    if !controller.discoveredWLEDDevices.isEmpty {
                        Text("发现 \(controller.discoveredWLEDDevices.count) 台")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Group {
                    if controller.discoveredWLEDDevices.isEmpty {
                        Text(controller.isScanningWLED
                             ? "正在扫描局域网中的 WLED 控制器（mDNS + 子网探测）…"
                             : "未扫描到 WLED 设备，可在下方直接通过 IP 添加，或确认设备与电脑处于同一局域网。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 108, alignment: .center)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    } else {
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(controller.discoveredWLEDDevices) { device in
                                    let exists = controller.existingWLEDInstance(host: device.host, ddpPort: device.ddpPort) != nil
                                    HStack(spacing: 10) {
                                        Image(systemName: "light.strip.2")
                                            .foregroundStyle(exists ? Color.secondary : Color.accentColor)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(device.name)
                                                    .font(.body.weight(.medium))
                                                    .foregroundStyle(exists ? .secondary : .primary)
                                                if exists {
                                                    Text("已添加")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.secondary.opacity(0.15))
                                                        .clipShape(Capsule())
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
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(Color.secondary.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            .padding(6)
                        }
                        .frame(height: 150)
                    }
                }
                .background(Color.secondary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("通过 IP / 域名手动添加")
                    .font(.subheadline.weight(.medium))

                HStack(spacing: 10) {
                    TextField("例如 192.168.1.50 或 wled.local", text: $controller.manualWLEDHost)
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
                    Text("已存在相同地址的实例「\(dup.name)」（\(trimmedManualHost):\(controller.manualWLEDDDPPort)），不能重复添加。")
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
            Text("重命名实例")
                .font(.headline)

            TextField("请输入新的实例名称", text: $controller.renameDraft)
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

private struct WLEDEffectSection: View {
    let info: WLEDDeviceInfo
    let manual: Bool
    let select: (Int) -> Void
    private final class Filter: ObservableObject {
        @Published var query = "" {
            didSet { if page != 0 { page = 0 } }
        }
        @Published var page = 0
    }
    @StateObject private var filter = Filter()
    private let pageSize = 24

    var body: some View {
        let results = info.effects.matchingEffects(filter.query)
        let pageCount = (results.count + pageSize - 1) / pageSize
        let page = min(filter.page, max(0, pageCount - 1))
        let items = results.dropFirst(page * pageSize).prefix(pageSize)
        Section("WLED 内置特效（共 \(info.effects.count) 个，切换时暂停屏幕同步）") {
            HStack {
                TextField("按名称或编号搜索特效", text: $filter.query)
                    .textFieldStyle(.roundedBorder)
                if !filter.query.isEmpty {
                    Text("\(results.count) 个结果").foregroundStyle(.secondary)
                    Button("清除") { filter.query = "" }
                }
            }
            if pageCount > 1 {
                HStack {
                    Button("上一页", systemImage: "chevron.left") { filter.page = page - 1 }
                        .disabled(page == 0)
                    Spacer()
                    Picker("特效页码", selection: Binding(get: { page }, set: { filter.page = $0 })) {
                        ForEach(0..<pageCount, id: \.self) { index in
                            Text("第 \(index + 1) 页，共 \(pageCount) 页").tag(index)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    Button("下一页", systemImage: "chevron.right") { filter.page = page + 1 }
                        .disabled(page + 1 >= pageCount)
                }
            }
            if results.isEmpty {
                Text("没有匹配的特效，请尝试其他名称或编号。").foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 184), spacing: 6)], spacing: 6) {
                    ForEach(items) { effect in
                        let selected = manual && info.currentEffectID == effect.id
                        Button {
                            select(effect.id)
                        } label: {
                            HStack(spacing: 5) {
                                Text("#\(effect.id)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(effect.name).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .help("#\(effect.id) \(effect.name)")
                    }
                }
            }
        }
    }
}
