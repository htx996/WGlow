import SwiftUI
import AppKit
import Combine
import HyperionCore

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let controller = AppController()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var menuBarHosting: NSHostingController<WindowContent<MenuBarView>>?
    private let menuActivity = WindowActivity()
    private let effectsActivity = WindowActivity()
    private var resizePending = false
    private var settingsWindow: NSWindow?
    private var diagnosticsWindow: NSWindow?
    private var effectsWindow: NSWindow?
    private let effectsSelection = EffectsSelection()
    private var cancellables: Set<AnyCancellable> = []
    private var appearanceObservation: NSKeyValueObservation?
    private var clickOutsideMonitor: Any?
    private var isShowingPermissionAlert = false
    private var isShuttingDown = false

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        controller.onPermissionRequired = { [weak self] in
            self?.presentPermissionAlert()
        }
        if #available(macOS 26.0, *) {
            // macOS 26+ 使用 Assets.car (AppIcon.icon) 原生适配浅色、深色、透明与色调图标，不覆盖 applicationIconImage
        } else {
            setupAdaptiveAppIcon()
        }
        setupApplicationMenu()
        setupStatusItem()
        setupPopover()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.fitSettingsWindow()
                self?.resizePopover()
            }
            .store(in: &cancellables)
        setupClickOutsideToEndEditing()
        observeCaptureStateForIcon()
        controller.handleAppLaunched()
        if controller.config.needsSetup { openSettingsWindow() }
    }

    // Accessory apps have no storyboard-provided Edit menu. Route standard
    // shortcuts to the current field editor, including inside sheets.
    private func setupApplicationMenu() {
        let menu = NSMenu()
        let application = NSMenu(title: "WGlow")
        application.addItem(withTitle: "设置", action: #selector(openAppAction), keyEquivalent: ",").target = self
        application.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        application.addItem(withTitle: "退出 WGlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let applicationItem = NSMenuItem()
        applicationItem.submenu = application
        menu.addItem(applicationItem)

        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        menu.addItem(editItem)
        NSApp.mainMenu = menu
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        let wasAllowed = controller.hasPermission
        controller.refreshCapturePermission()
        if controller.hasPermission && (!wasAllowed || controller.config.needsSetup || controller.displays.isEmpty) {
            Task { await controller.refreshDisplays() }
        }
    }

    /// 点击设置窗口内任意非输入框空白区域时，自动取消当前输入框焦点（蓝色选框）
    private func setupClickOutsideToEndEditing() {
        clickOutsideMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self,
                  let win = self.settingsWindow,
                  event.window === win,
                  let firstResponder = win.firstResponder,
                  firstResponder is NSTextView || firstResponder is NSTextField else {
                return event
            }
            if let hit = win.contentView?.hitTest(event.locationInWindow) {
                if hit is NSTextField || hit is NSTextView || hit.enclosingScrollView?.documentView is NSTextView {
                    return event
                }
            }
            win.makeFirstResponder(nil)
            return event
        }
    }

    private func presentPermissionAlert() {
        guard !isShowingPermissionAlert else { return }
        isShowingPermissionAlert = true
        defer { isShowingPermissionAlert = false }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "需要屏幕录制权限"
        alert.informativeText = "WGlow 需要屏幕录制权限才能让灯光与画面实时同步。点击“前往系统设置”后，请在列表中允许 WGlow 并重新启动应用"
        alert.addButton(withTitle: "前往系统设置")
        alert.addButton(withTitle: "稍后")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            controller.requestPermissionAndOpenSettings()
        }
    }

    /// 重复点击 Dock / Finder / 启动台里的 WGlow.app 时，弹出菜单栏控制面板而非空白窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let button = statusItem?.button, !flag {
            showPopover(relativeTo: button)
        }
        return false
    }

    private func setupAdaptiveAppIcon() {
        applyAdaptiveAppIcon()
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                self?.applyAdaptiveAppIcon()
            }
        }
    }

    private func applyAdaptiveAppIcon() {
        let match = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        let resourceName = (match == .aqua) ? "AppIcon_Light" : "AppIcon"
        if let url = Bundle.main.url(forResource: resourceName, withExtension: "icns"),
           let img = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = img
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            applyMenuBarIcon(to: button, capturing: controller.isCapturing, style: controller.config.menuBarIconStyle)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    private func setupPopover() {
        let root = MenuBarView(
            controller: controller,
            onOpenApp: { [weak self] in
                self?.openSettingsWindow()
            },
            onEffects: { [weak self] id in self?.openEffects(id) },
            onQuit: { [weak self] in
                self?.closePopover()
                NSApp.terminate(nil)
            },
            onSizeChange: { [weak self] in
                guard let self, self.popover.isShown, !self.resizePending else { return }
                self.resizePending = true
                DispatchQueue.main.async { [weak self] in
                    self?.resizePending = false
                    self?.resizePopover()
                }
            }
        )
        let hosting = NSHostingController(rootView: WindowContent(activity: menuActivity, content: root))
        hosting.sizingOptions = []
        menuBarHosting = hosting
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.delegate = self
        NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .sink { [weak self] notification in
                guard let self, self.popover.isShown,
                      let window = self.menuBarHosting?.view.window,
                      notification.object as? NSWindow === window else { return }
                self.menuActivity.setVisible(window.occlusionState.contains(.visible))
            }
            .store(in: &cancellables)
    }

    func popoverDidShow(_ notification: Notification) {
        // AppKit may reset key status when the opening animation completes.
        focusMenuPopover()
        menuActivity.setVisible(menuBarHosting?.view.window?.occlusionState.contains(.visible) == true)
    }

    func popoverWillClose(_ notification: Notification) {
        menuActivity.setVisible(false)
    }

    private func observeCaptureStateForIcon() {
        Publishers.CombineLatest(
            controller.$isCapturing.removeDuplicates(),
            controller.$config.map(\.menuBarIconStyle).removeDuplicates()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] capturing, style in
            guard let self, let button = self.statusItem?.button else { return }
            self.applyMenuBarIcon(to: button, capturing: capturing, style: style)
        }
        .store(in: &cancellables)
    }

    private func applyMenuBarIcon(to button: NSStatusBarButton, capturing: Bool, style: MenuBarIconStyle) {
        button.image = makeMenuBarImage(capturing: capturing, style: style)
        button.appearsDisabled = !capturing
    }

    /// 加载打包的 WLED 多分辨率菜单栏图标（1x/2x/3x）：
    /// - 流光溢彩关闭：统一为模板图标 + `appearsDisabled = true`（原生浅灰色）
    /// - 流光溢彩开启：按设置显示单色（深色菜单栏为白色）或全彩 W 图标
    private func makeMenuBarImage(capturing: Bool, style: MenuBarIconStyle) -> NSImage? {
        let img = NSImage(size: NSSize(width: 18, height: 18))
        let files = ["menubar_color_18", "menubar_color_18@2x", "menubar_color_18@3x"]
        var loaded = false
        for name in files {
            if let url = Bundle.main.url(forResource: name, withExtension: "png"),
               let data = try? Data(contentsOf: url),
               let rep = NSBitmapImageRep(data: data) {
                rep.size = NSSize(width: 18, height: 18)
                img.addRepresentation(rep)
                loaded = true
            }
        }
        guard loaded else {
            let fallback = NSImage(systemSymbolName: "lightbulb", accessibilityDescription: "WGlow")
            fallback?.isTemplate = true
            return fallback
        }
        img.isTemplate = (!capturing || style == .monochrome)
        img.accessibilityDescription = "WGlow"
        return img
    }

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(relativeTo: sender)
            return
        }

        let isRightClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))

        if isRightClick {
            closePopover()
            showRightClickMenu(from: sender)
        } else {
            togglePopover(relativeTo: sender)
        }
    }

    private func presentWindow(_ win: NSWindow) {
        if popover.isShown { closePopover() }
        if win.isMiniaturized { win.deminiaturize(nil) }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func auxiliaryWindow<Content: View>(_ title: String, content: Content) -> NSWindow {
        let win = NSWindow(contentViewController: NSHostingController(rootView:
            content.frame(minWidth: 500, idealWidth: 690, minHeight: 320, idealHeight: 550)))
        win.title = title
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        return win
    }

    private func openDiagnostics() {
        if diagnosticsWindow == nil {
            diagnosticsWindow = auxiliaryWindow("诊断", content:
                DiagnosticsView(controller: controller, metrics: controller.diagnostics))
        }
        if let win = diagnosticsWindow {
            presentWindow(win)
            updateWindowVisibility(win)
        }
    }

    private func openEffects(_ id: UUID) {
        effectsSelection.id = id
        if effectsWindow == nil {
            effectsWindow = auxiliaryWindow("更多特效", content:
                WindowContent(activity: effectsActivity,
                    content: EffectsView(controller: controller, selection: effectsSelection)))
        }
        if let win = effectsWindow { presentWindow(win) }
    }

    private func updateWindowVisibility(_ win: NSWindow, hiding: Bool = false) {
        let visible = !hiding && win.isVisible && !win.isMiniaturized && win.occlusionState.contains(.visible)
        if win === diagnosticsWindow { controller.diagnostics.isVisible = visible }
        if win === effectsWindow { effectsActivity.setVisible(visible) }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if let win = notification.object as? NSWindow { updateWindowVisibility(win) }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if let win = notification.object as? NSWindow { updateWindowVisibility(win, hiding: true) }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        windowDidChangeOcclusionState(notification)
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        updateWindowVisibility(win, hiding: true)
        if win === diagnosticsWindow {
            diagnosticsWindow = nil
        } else if win === effectsWindow {
            effectsWindow = nil
        }
    }

    private func showPopover(relativeTo button: NSStatusBarButton) {
        guard !popover.isShown else { return }
        controller.refreshCapturePermission()
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        resizePopover(forOpening: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        focusMenuPopover()
    }

    private func focusMenuPopover() {
        // Keep focus local to the status-item panel without raising the settings window.
        guard popover.isShown, let window = menuBarHosting?.view.window,
              window.isVisible, window.canBecomeKey, !window.isKeyWindow else { return }
        window.makeKey()
    }

    private func resizePopover(forOpening: Bool = false) {
        guard forOpening || popover.isShown,
              let hosting = menuBarHosting,
              let screen = statusItem?.button?.window?.screen ?? NSScreen.main else { return }
        let limit = WindowLayout.menuLimit(visible: screen.visibleFrame)
        let size = hosting.sizeThatFits(in: limit)
        let target = CGSize(width: limit.width, height: min(limit.height, ceil(size.height)))
        if popover.contentSize != target { popover.contentSize = target }
    }

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            closePopover()
        } else {
            showPopover(relativeTo: button)
        }
    }

    private func closePopover() {
        popover.performClose(nil)
    }

    private func showRightClickMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()

        let statusText: String
        if let message = controller.displayWaitMessage {
            statusText = message
        } else if controller.isCapturing {
            let enabledCount = controller.config.instances.filter(\.isEnabled).count
            statusText = "已启用 \(enabledCount) 台设备"
        } else {
            statusText = "已待机"
        }
        let statusItemEntry = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusItemEntry.isEnabled = false
        menu.addItem(statusItemEntry)

        menu.addItem(NSMenuItem.separator())

        let openItem = NSMenuItem(title: "打开 WGlow", action: #selector(openAppAction), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitAppAction), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        if let item = statusItem {
            item.menu = menu
            button.performClick(nil)
            item.menu = nil
        }
    }

    @objc private func openAppAction() {
        openSettingsWindow()
    }

    @objc private func quitAppAction() {
        NSApp.terminate(nil)
    }

    private func openSettingsWindow() {
        if popover.isShown { closePopover() }
        if let win = settingsWindow {
            if win.isMiniaturized { win.deminiaturize(nil) }
            fitSettingsWindow()
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let root = SettingsView(controller: controller,
            onDiagnostics: { [weak self] in self?.openDiagnostics() },
            onEffects: { [weak self] id in self?.openEffects(id) },
            onContentHeight: { [weak self] height in self?.fitSettingsWindow(contentHeight: height) })
            .frame(minWidth: 640, minHeight: 360)
        // Reuse the settings view across open/close without invalidating its
        // entire environment whenever AppKit changes the occlusion state.
        let hosting = NSHostingController(rootView: root)
        // AppKit sizes this window from the measured form. Give the hosting
        // view the intended width before it builds the grouped form.
        hosting.sizingOptions = []
        let initial: CGFloat? = controller.selectedSettingsTab == 4 ? WindowLayout.generalHeight : nil
        let frame = (statusItem?.button?.window?.screen ?? NSScreen.main).map {
            WindowLayout.settingsFrame(visible: $0.visibleFrame, preferredHeight: initial)
        }
        if let frame { hosting.view.setFrameSize(frame.size) }
        let win = NSWindow(contentViewController: hosting)
        win.title = "WGlow 设置"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.titleVisibility = .hidden
        win.toolbarStyle = .unified
        win.contentMinSize = NSSize(width: 640, height: 360)
        if let frame { win.setFrame(frame, display: false) }
        win.isReleasedWhenClosed = false
        win.delegate = self
        settingsWindow = win

        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func fitSettingsWindow(contentHeight: CGFloat? = nil) {
        guard let win = settingsWindow, !win.styleMask.contains(.fullScreen),
              let screen = win.screen ?? NSScreen.main else { return }
        guard !win.inLiveResize else { return }
        let chrome = win.frame.height - win.contentLayoutRect.height
        let preferred = contentHeight.map { max(360, $0) + chrome }
        let frame = WindowLayout.settingsFrame(visible: screen.visibleFrame, current: win.frame,
                                               preferredHeight: preferred)
        guard frame != win.frame else { return }
        // The form has already measured the final height. Apply it in one layout pass.
        win.setFrame(frame, display: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isShuttingDown else { return .terminateLater }
        isShuttingDown = true
        controller.flushConfigSave()

        Task { @MainActor in
            // 等待设备归还；HTTP 客户端本身具有请求超时。
            await self.controller.shutdownAndTurnOffWLEDs()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

