import CoreGraphics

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
}
