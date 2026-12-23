import SwiftUI

/// Spacing and radii from DESIGN.md. Rhythm 4 / 8 / 10 / 12 / 14.
public enum Metrics {
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 10
    public static let lg: CGFloat = 12
    public static let xl: CGFloat = 14
    public static let inspectorBlock: CGFloat = 18
    public static let inspectorPadding: CGFloat = 20
    public static let contentPadding: CGFloat = 40
    public static let contentMaxWidth: CGFloat = 780

    public static let rowRadius: CGFloat = 8
    public static let attentionRadius: CGFloat = 10
    public static let groupRadius: CGFloat = 14

    public static let inspectorWidth: CGFloat = 340
    /// Below this window width the sidebar starts hidden, as in the compact artboard.
    public static let compactWindowWidth: CGFloat = 1200
    public static let diffInspectorWidth: CGFloat = 400
    public static let sidebarWidth: CGFloat = 232

    /// Widest chat column in a window. It leaves room for the sidebar whether that is open or not,
    /// so text keeps its line breaks while the sidebar slides.
    public static func chatColumn(window width: CGFloat) -> CGFloat {
        min(contentMaxWidth, max(320, width - sidebarColumn - 2 * contentPadding))
    }

    /// Width a scroll bar takes from the text when macOS always shows it. The message box has none, so
    /// the conversation above it gives this up to keep the same left edge.
    @MainActor static var scrollBar: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    /// The sidebar with its divider, as macOS lays it out at `sidebarWidth`.
    private static let sidebarColumn: CGFloat = 240
}

extension EnvironmentValues {
    /// Set by the window from its own width.
    @Entry var chatColumnWidth = Metrics.contentMaxWidth
}
