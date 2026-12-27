import Foundation

/// Sizes in screen points. Both calculations use the visible frame of the
/// actual display, including its origin on multi-monitor desktops.
public enum WindowLayout {
    public static let generalHeight: CGFloat = 504
    public static let settingsHeightLimit: CGFloat = 694

    /// Resize from the bottom edge so the toolbar stays under the pointer.
    /// A nil preference preserves the current size when reopening the window.
    public static func settingsFrame(visible: CGRect, current: CGRect? = nil,
                                     preferredHeight: CGFloat? = nil) -> CGRect {
        let safe = visible.insetBy(dx: min(12, visible.width / 8), dy: min(12, visible.height / 8))
        let width = min(current?.width ?? 740, safe.width)
        let requested = preferredHeight.map { min(ceil($0), settingsHeightLimit) }
        let height = min(requested ?? current?.height ?? settingsHeightLimit, safe.height)
        let x = current?.minX ?? (safe.midX - width / 2).rounded()
        let y = current.map { $0.maxY - height } ?? (safe.midY - height / 2).rounded()
        return CGRect(x: max(safe.minX, min(x, safe.maxX - width)),
                      y: max(safe.minY, min(y, safe.maxY - height)), width: width, height: height)
    }

    /// AppKit anchors the popover. Leave room for its arrow and outer insets.
    public static func menuLimit(visible: CGRect) -> CGSize {
        CGSize(width: min(352, max(1, visible.width - 24)),
               height: max(1, visible.height - 44))
    }
}
