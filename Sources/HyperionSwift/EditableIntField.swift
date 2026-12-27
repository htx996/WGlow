import AppKit
import SwiftUI

/// Keep a live numeric binding while allowing a temporarily empty field editor.
struct EditableIntField: NSViewRepresentable {
    @Binding var value: Int
    var minValue: Int = 0
    var maxValue: Int = 4096
    var alignment: NSTextAlignment = .right
    var wraps = false
    var onEditingChanged: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.alignment = alignment
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.isEditable = true
        field.isSelectable = true
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.stringValue = String(value)
        field.delegate = context.coordinator
        field.toolTip = "↑ / ↓ 调整 1，按住 Shift 调整 10。回车确认，Esc 撤销本次编辑。"
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil, field.stringValue != String(value) {
            field.stringValue = String(value)
        }
    }

    private func clamped(_ number: Int) -> Int {
        min(maxValue, max(minValue, number))
    }

    private func adjusted(by delta: Int) -> Int {
        let base = clamped(value)
        guard wraps else { return clamped(base + delta) }
        let count = maxValue - minValue + 1
        return minValue + ((base - minValue + delta) % count + count) % count
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: EditableIntField
        private var original: Int?

        init(_ parent: EditableIntField) { self.parent = parent }

        private func apply(_ value: Int) {
            if original == nil {
                original = parent.value
                parent.onEditingChanged(true)
            }
            if parent.value != value { parent.value = value }
        }

        func control(_ control: NSControl, textView: NSTextView,
                     doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            let delta: Int
            switch command {
            case #selector(NSResponder.moveUp(_:)): delta = 1
            case #selector(NSResponder.moveDown(_:)): delta = -1
            case #selector(NSResponder.moveUpAndModifySelection(_:)): delta = 10
            case #selector(NSResponder.moveDownAndModifySelection(_:)): delta = -10
            case #selector(NSResponder.cancelOperation(_:)):
                let restored = original ?? parent.value
                textView.string = String(restored)
                apply(restored)
                control.window?.makeFirstResponder(nil)
                original = nil
                return true
            default:
                // AppKit handles Return, Tab, Backtab and text editing shortcuts.
                return false
            }

            let next = String(parent.adjusted(by: delta))
            if textView.string != next {
                textView.insertText(next, replacementRange: NSRange(location: 0, length: textView.string.utf16.count))
            }
            textView.selectAll(nil)
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
            let digits = editor.string.filter { $0.isASCII && $0.isNumber }
            if editor.string != digits { editor.string = digits }
            guard !digits.isEmpty else { return }
            apply(parent.clamped(Int(digits) ?? parent.maxValue))
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            defer {
                if original != nil { parent.onEditingChanged(false) }
                original = nil
            }
            guard let field = notification.object as? NSTextField else { return }
            let number = parent.clamped(Int(field.stringValue) ?? parent.value)
            if parent.value != number { parent.value = number }
            field.stringValue = String(number)
        }
    }
}
