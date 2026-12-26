import SwiftUI
import AppKit
import Combine
import HyperionCore

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let controller = AppController()
    private var statusItem: NSStatusItem?
    private var menuBarPanel: NSPanel?
    private var menuBarHosting: NSHostingController<MenuBarView>?
    private var panelGlobalMonitor: Any?
    private var panelLocalMonitor: Any?
    private var settingsWindow: NSWindow?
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
        setupStatusItem()
        setupPopover()
        setupClickOutsideToEndEditing()
        observeCaptureStateForIcon()
        controller.handleAppLaunched()
        // 启动时仅驻留菜单栏，不弹出任何主窗口或空白设置窗口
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
        alert.messageText = "需要“屏幕录制”权限"
        alert.informativeText = "WGlow 需要屏幕录制权限才能实时采集画面颜色并同步到 WLED 灯带。点击“前往系统设置”后，请在列表中允许 WGlow 并重新启动应用。"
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
                self?.closePopover()
                self?.openSettingsWindow()
            },
            onQuit: { [weak self] in
                self?.closePopover()
                NSApp.terminate(nil)
            }
        )
        let hosting = NSHostingController(rootView: root)
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        menuBarHosting = hosting

        func legacyContainer() -> NSView {
            let visual = NSVisualEffectView()
            visual.material = .popover
            visual.blendingMode = .behindWindow
            visual.state = .active
            visual.wantsLayer = true
            visual.layer?.cornerRadius = 18
            visual.layer?.masksToBounds = true
            visual.addSubview(hosting.view)
            NSLayoutConstraint.activate([
                hosting.view.leadingAnchor.constraint(equalTo: visual.leadingAnchor),
                hosting.view.trailingAnchor.constraint(equalTo: visual.trailingAnchor),
                hosting.view.topAnchor.constraint(equalTo: visual.topAnchor),
                hosting.view.bottomAnchor.constraint(equalTo: visual.bottomAnchor)
            ])
            return visual
        }

        let container: NSView
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 22
            glass.contentView = hosting.view
            container = glass
        } else {
            container = legacyContainer()
        }
        #else
        container = legacyContainer()
        #endif

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 330, height: 340),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = container
        menuBarPanel = panel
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

    private func updateUIVisibility() {
        let popOpen = menuBarPanel?.isVisible ?? false
        let winOpen = settingsWindow?.isVisible ?? false
        controller.isUIVisible = popOpen || winOpen
    }

    func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.updateUIVisibility()
        }
    }

    private func showPopover(relativeTo button: NSStatusBarButton) {
        guard let panel = menuBarPanel, let hosting = menuBarHosting, !panel.isVisible else { return }

        // 先按 SwiftUI 真实内容高度计算面板尺寸，并贴合状态栏图标下方居中浮起（留 6pt 呼吸间距）
        hosting.view.layoutSubtreeIfNeeded()
        let fitted = hosting.view.fittingSize
        let panelWidth = max(330, fitted.width)
        let panelHeight = max(200, fitted.height)

        if let buttonWin = button.window {
            let buttonRect = buttonWin.convertToScreen(button.convert(button.bounds, to: nil))
            var originX = buttonRect.midX - panelWidth / 2
            var originY = buttonRect.minY - panelHeight - 6
            if let screenFrame = (buttonWin.screen ?? NSScreen.main)?.visibleFrame {
                originX = max(screenFrame.minX + 8, min(originX, screenFrame.maxX - panelWidth - 8))
                originY = max(screenFrame.minY + 8, originY)
            }
            panel.setFrame(NSRect(x: originX, y: originY, width: panelWidth, height: panelHeight), display: true)
        } else {
            panel.setContentSize(NSSize(width: panelWidth, height: panelHeight))
        }

        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        installPanelDismissMonitors()
        updateUIVisibility()
    }

    private func isPointInsideStatusItem(_ screenPoint: NSPoint) -> Bool {
        guard let buttonWin = statusItem?.button?.window else { return false }
        return buttonWin.frame.insetBy(dx: -4, dy: -4).contains(screenPoint)
    }

    private func installPanelDismissMonitors() {
        removePanelDismissMonitors()
        panelGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, !self.isPointInsideStatusItem(point) else { return }
                self.closePopover()
            }
        }
        panelLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.menuBarPanel, panel.isVisible else { return event }
            if event.type == .keyDown && event.keyCode == 53 {
                self.closePopover()
                return nil
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                let point = NSEvent.mouseLocation
                if event.window !== panel
                    && event.window !== self.statusItem?.button?.window
                    && !self.isPointInsideStatusItem(point) {
                    self.closePopover()
                }
            }
            return event
        }
    }

    private func removePanelDismissMonitors() {
        if let m = panelGlobalMonitor {
            NSEvent.removeMonitor(m)
            panelGlobalMonitor = nil
        }
        if let m = panelLocalMonitor {
            NSEvent.removeMonitor(m)
            panelLocalMonitor = nil
        }
    }

    private func togglePopover(relativeTo button: NSStatusBarButton) {
        guard let panel = menuBarPanel else { return }
        if panel.isVisible {
            closePopover()
        } else {
            showPopover(relativeTo: button)
        }
    }

    private func closePopover() {
        removePanelDismissMonitors()
        menuBarPanel?.orderOut(nil)
        updateUIVisibility()
    }

    private func showRightClickMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()

        let statusText: String
        if let message = controller.displayWaitMessage {
            statusText = message
        } else if controller.isCapturing {
            let enabledCount = controller.config.instances.filter(\.isEnabled).count
            statusText = String(format: "%d 个实例同步中 · %.0f fps", enabledCount, controller.captureFPS)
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
        if let win = settingsWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            updateUIVisibility()
            return
        }

        let root = SettingsView(controller: controller)
            .frame(minWidth: 680, minHeight: 620)
        let hosting = NSHostingController(rootView: root)
        let win = NSWindow(contentViewController: hosting)
        win.title = "WGlow 设置"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = false
        win.setContentSize(NSSize(width: 720, height: 700))
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        settingsWindow = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateUIVisibility()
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

