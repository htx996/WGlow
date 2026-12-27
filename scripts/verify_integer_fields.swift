// swiftc -parse-as-library Sources/HyperionSwift/EditableIntField.swift scripts/verify_integer_fields.swift -o /tmp/WGlowFields && /tmp/WGlowFields
import SwiftUI
import AppKit

/// Run the production representable with AppKit's field editor. No global events,
/// capture permission, devices, settings store or visible windows are required.
@main @MainActor
struct VerifyIntegerFields {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var count = 35
        var offset = 0
        var port = 80
        let content = HStack {
            EditableIntField(value: Binding(get: { count }, set: { count = $0 }))
            EditableIntField(value: Binding(get: { offset }, set: { offset = $0 }), maxValue: 6, wraps: true)
            EditableIntField(value: Binding(get: { port }, set: { port = $0 }), minValue: 1, maxValue: 65535)
        }.frame(width: 240, height: 48)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 240, height: 48),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.display()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        func fields(_ root: NSView) -> [NSTextField] {
            if let field = root as? NSTextField { return [field] }
            return root.subviews.flatMap { fields($0) }
        }
        let inputs = fields(host).sorted { $0.convert($0.bounds, to: host).minX < $1.convert($1.bounds, to: host).minX }
        precondition(inputs.count == 3)
        let a = inputs[0], b = inputs[1], portField = inputs[2]
        window.recalculateKeyViewLoop()
        func focus(_ field: NSTextField) {
            precondition(window.makeFirstResponder(field))
            field.currentEditor()!.selectAll(nil)
        }
        func key(_ code: UInt16, _ chars: String, shift: Bool = false, repeatKey: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                                        modifierFlags: shift ? [.shift] : [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        characters: chars, charactersIgnoringModifiers: chars,
                                        isARepeat: repeatKey, keyCode: code)!
            window.firstResponder!.keyDown(with: event)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        func up(_ shift: Bool = false, repeatKey: Bool = false) { key(126, "\u{F700}", shift: shift, repeatKey: repeatKey) }
        func down(_ shift: Bool = false) { key(125, "\u{F701}", shift: shift) }
        func check(_ condition: Bool, _ reason: String) {
            if !condition {
                print("FAIL", reason, count, offset, a.stringValue, b.stringValue, window.firstResponder as Any)
                exit(1)
            }
            print("PASS", reason)
        }
        focus(a)
        up()
        check(count == 36 && a.stringValue == "36", "up")
        down()
        check(count == 35, "down")
        up(true)
        check(count == 45, "shift up")
        down(true)
        check(count == 35, "shift down")
        for _ in 0..<4 { up(repeatKey: true) }
        check(count == 39, "key repeat")
        key(53, "\u{1b}")
        check(count == 35 && a.stringValue == "35" && a.currentEditor() == nil, "escape restores original")
        focus(a)
        key(51, "\u{7f}")
        check(a.stringValue.isEmpty && count == 35, "empty intermediate")
        key(22, "6")
        key(20, "3")
        check(count == 63, "retype")
        key(36, "\r")
        check(count == 63 && a.stringValue == "63", "return commits")
        focus(a)
        key(18, "1")
        up(true)
        check(count == 11, "mixed edit")
        key(53, "\u{1b}")
        check(count == 63, "escape restores committed value")
        focus(a)
        up()
        key(48, "\t")
        check(count == 64 && b.currentEditor() != nil, "tab commits and advances")
        down()
        check(offset == 6, "wrap backward")
        up()
        check(offset == 0, "wrap forward")
        down(true)
        check(offset == 4, "large step on short ring")
        key(48, "\u{19}", shift: true)
        check(offset == 4 && a.currentEditor() != nil, "backtab")
        a.currentEditor()!.selectAll(nil)
        key(29, "0")
        down()
        check(count == 0, "minimum")
        a.currentEditor()!.selectAll(nil)
        for _ in 0..<5 { key(25, "9") }
        up()
        check(count == 4096 && a.stringValue == "4096", "maximum")
        for _ in 0..<5 { up(repeatKey: true) }
        check(count == 4096, "repeats at upper limit")
        focus(portField)
        key(51, "\u{7f}")
        key(36, "\r")
        check(port == 80 && portField.stringValue == "80", "empty commit keeps last valid value")
        focus(portField)
        key(29, "0")
        down(true)
        check(port == 1 && portField.stringValue == "1", "port minimum")
        key(53, "\u{1b}")
        check(port == 80, "port escape")
        focus(portField)
        for _ in 0..<6 { key(25, "9") }
        key(36, "\r")
        check(port == 65535 && portField.stringValue == "65535", "port maximum")
        focus(portField)
        key(51, "\u{7f}")
        down()
        check(port == 65534, "step after clearing")
        key(53, "\u{1b}")
        check(port == 65535, "undo after clear and step")
    }
}
