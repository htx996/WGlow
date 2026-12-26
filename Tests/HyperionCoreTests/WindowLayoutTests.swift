import Foundation
import Network
import Testing
@testable import HyperionCore

@Suite("Settings and menu bar")
struct WindowLayoutTests {
    @Test func smallScreenAboveDock() {
        let visible = CGRect(x: 0, y: 48, width: 1434, height: 582)
        let frame = WindowLayout.settingsFrame(visible: visible)
        #expect(frame == CGRect(x: 347, y: 60, width: 740, height: 558))
        let menu = WindowLayout.menuLimit(visible: visible)
        #expect(menu == CGSize(width: 352, height: 538))
    }

    @Test func secondaryDisplayAndUnplugging() {
        let visible = CGRect(x: -1920, y: -220, width: 1920, height: 1080)
        let centered = WindowLayout.settingsFrame(visible: visible)
        #expect(centered.midX == visible.midX)
        #expect(centered.midY == visible.midY)
        let moved = centered.offsetBy(dx: 110, dy: 48)
        #expect(WindowLayout.settingsFrame(visible: visible, current: moved) == moved)
        let main = CGRect(x: 0, y: 0, width: 1280, height: 650)
        let restored = WindowLayout.settingsFrame(visible: main, current: moved)
        #expect(main.contains(restored))
        #expect(restored.width == moved.width)
    }

    @Test func narrowPopoverLeavesRoomForSystemChrome() {
        let limit = WindowLayout.menuLimit(visible: CGRect(x: -320, y: 0, width: 320, height: 360))
        #expect(limit.width == 296)
        #expect(limit.height == 316)
    }

    @Test func localizedErrors() {
        #expect(NWError.posix(.ECONNREFUSED).wglowMessage.contains("端口"))
        let custom = NSError(domain: "Test", code: 7, userInfo: [NSLocalizedDescriptionKey: "Specific diagnostic"])
        #expect(custom.wglowMessage == "Specific diagnostic")
        #expect(URLError(.cannotConnectToHost).wglowMessage.contains("端口"))
        #expect(URLError(.timedOut).wglowMessage.contains("超时"))
        #expect(CocoaError(.fileReadNoSuchFile).wglowMessage.contains("文件不存在"))
        #expect(ScreenCaptureError.permissionDenied.wglowMessage == ScreenCaptureError.permissionDenied.localizedDescription)
    }
}
