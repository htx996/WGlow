import SwiftUI
import HyperionCore

/// Keep pending state local so a network request does not redraw every device.
private final class RequestState: ObservableObject {
    @Published var pending = false

    @MainActor func perform(_ operation: @MainActor @escaping () async -> Void) {
        guard !pending else { return }
        pending = true
        Task { @MainActor in
            defer { pending = false }
            await operation()
        }
    }
}

struct DeviceRefreshButton: View {
    let controller: AppController
    let id: UUID
    @StateObject private var request = RequestState()

    var body: some View {
        Button {
            request.perform { await controller.refreshDeviceInfo(for: id) }
        } label: {
            Label("刷新", systemImage: "arrow.clockwise")
                .opacity(request.pending ? 0 : 1)
                .overlay {
                    if request.pending { ProgressView().controlSize(.mini) }
                }
        }
        .disabled(request.pending)
        .help("刷新设备状态")
        .accessibilityLabel(request.pending ? "正在刷新" : "刷新设备状态")
    }
}

struct DevicePowerSwitch: View {
    let controller: AppController
    let device: LEDInstanceConfig
    let isOn: Bool
    @StateObject private var request = RequestState()

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { on in
            request.perform { await controller.setWLEDPower(id: device.id, on: on) }
        })) {
            Label("灯带电源", systemImage: "power")
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(request.pending || controller.locatingInstanceID == device.id)
        .help(request.pending ? "正在更新电源状态" : (isOn ? "关闭灯带" : "打开灯带"))
        .accessibilityLabel("\(device.name)电源")
    }
}

struct RemoveDeviceButton: View {
    let controller: AppController
    let device: LEDInstanceConfig
    private final class Dialog: ObservableObject { @Published var presented = false }
    @StateObject private var dialog = Dialog()

    var body: some View {
        Button("移除设备", systemImage: "trash", role: .destructive) {
            dialog.presented = true
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("从 WGlow 移除设备")
        .accessibilityLabel("移除设备 \(device.name)")
        .alert("移除「\(device.name)」？", isPresented: $dialog.presented) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { controller.removeInstance(id: device.id) }
        } message: {
            Text(controller.captureRequested
                 ? "将删除这台设备在 WGlow 中的设置，并中断当前同步。"
                 : "将删除这台设备在 WGlow 中的设置。")
        }
    }
}
