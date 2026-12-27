import SwiftUI

@MainActor
final class WindowActivity: ObservableObject {
    @Published private(set) var visible = false

    func setVisible(_ value: Bool) {
        if visible != value { visible = value }
    }
}

private enum WindowMotionKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var windowMotion: Bool {
        get { self[WindowMotionKey.self] }
        set { self[WindowMotionKey.self] = newValue }
    }
}

/// Only opt discrete UI changes into animation. Capture metrics never drive this value.
struct WindowContent<Content: View>: View {
    @ObservedObject var activity: WindowActivity
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content.environment(\.windowMotion, activity.visible && !reduceMotion)
    }
}

private struct PrimaryAction: ViewModifier {
    @Environment(\.controlActiveState) private var controlState
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), controlState == .key,
           !reduceTransparency, contrast == .standard {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.borderedProminent)
        }
        #else
        content.buttonStyle(.borderedProminent)
        #endif
    }
}

private struct Feedback<Value: Equatable>: ViewModifier {
    @Environment(\.windowMotion) private var motion
    let value: Value

    func body(content: Content) -> some View {
        content.animation(motion ? .easeOut(duration: 0.16) : nil, value: value)
    }
}

extension View {
    func primaryActionStyle() -> some View { modifier(PrimaryAction()) }

    func feedback<Value: Equatable>(for value: Value) -> some View {
        modifier(Feedback(value: value))
    }
}
