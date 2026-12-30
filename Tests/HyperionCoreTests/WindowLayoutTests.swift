import Foundation
import Network
import Testing
@testable import HyperionCore

@Suite("Settings and menu bar")
struct WindowLayoutTests {
    @Test func smallScreenAboveDock() {
        let visible = CGRect(x: 0, y: 48, width: 1434, height: 582)
        let frame = WindowLayout.settingsFrame(visible: visible)
        #expect(frame == CGRect(x: 347, y: 64, width: 740, height: 550))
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

    @Test func defaultSizeIsIndependentOfPageContent() {
        let screen = CGRect(x: -1920, y: 18, width: 1920, height: 1040)
        let initial = WindowLayout.settingsFrame(visible: screen)
        #expect(initial.size == CGSize(width: 740, height: 550))
        #expect(initial.midY == screen.midY && initial.midX == screen.midX)
    }

    @Test func preserveManualFramesIncludingEdgesAndLargeHeights() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        for manual in [CGRect(x: 300, y: 100, width: 860, height: 820),
                       CGRect(x: 0, y: 0, width: 640, height: 412), screen] {
            #expect(WindowLayout.settingsFrame(visible: screen, current: manual) == manual)
        }
    }

    @Test func smallerDisplayClampsRestoredFrameAndKeepsItStable() {
        let visible = CGRect(x: 0, y: 44, width: 800, height: 506)
        let large = CGRect(x: 70, y: 62, width: 910, height: 840)
        let restored = WindowLayout.settingsFrame(visible: visible, current: large)
        #expect(restored == visible)
        #expect(WindowLayout.settingsFrame(visible: visible, current: restored) == restored)
        #expect(WindowLayout.settingsFrame(visible: visible).height == 482)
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
