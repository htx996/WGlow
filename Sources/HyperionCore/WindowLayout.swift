import Foundation

/// Sizes in screen points. Both calculations use the visible frame of the
/// actual display, including its origin on multi-monitor desktops.
public enum WindowLayout {
    public static let settingsDefaultSize = CGSize(width: 740, height: 550)

    /// Center a new window. Keep a restored or manually resized window intact
    /// whenever it still fits the current display's usable area.
    public static func settingsFrame(visible: CGRect, current: CGRect? = nil) -> CGRect {
        if let current, visible.contains(current) { return current }
        let bounds = current == nil
            ? visible.insetBy(dx: min(12, visible.width / 8), dy: min(12, visible.height / 8))
            : visible
        let size = current?.size ?? settingsDefaultSize
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let x = current?.minX ?? (bounds.midX - width / 2).rounded()
        let y = current.map { $0.maxY - height } ?? (bounds.midY - height / 2).rounded()
        return CGRect(x: max(bounds.minX, min(x, bounds.maxX - width)),
                      y: max(bounds.minY, min(y, bounds.maxY - height)), width: width, height: height)
    }

    /// AppKit anchors the popover. Leave room for its arrow and outer insets.
    public static func menuLimit(visible: CGRect) -> CGSize {
        CGSize(width: min(352, max(1, visible.width - 24)),
               height: max(1, visible.height - 44))
    }
}
