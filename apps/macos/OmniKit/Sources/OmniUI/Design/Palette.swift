import AppKit
import SwiftUI

/// Colors that carry readable text. Vivid system colors (`Color.blue` and friends) are for marks;
/// text, links and filled buttons use Apple's increased-contrast values of the same hues so they
/// hold WCAG AA on every surface (DESIGN.md, "The Two Strengths Rule").
public enum Palette {
    public static let blueText = dynamic(light: 0x1E6EF4, dark: 0x5CB8FF)
    public static let greenText = dynamic(light: 0x008932, dark: 0x4AD968)
    public static let orangeText = dynamic(light: 0xC55300, dark: 0xFFA056)
    public static let redText = dynamic(light: 0xE9152D, dark: 0xFF6165)
    /// Opaque secondary text; the system's translucent secondary label fails AA on tinted rows.
    public static let secondaryText = dynamic(light: 0x636366, dark: 0x98989D, highLight: 0x3A3A3C, highDark: 0xC7C7CC)

    /// Pipeline stages not reached yet.
    public static let stageTodo = dynamic(light: 0xC7C7CC, dark: 0x5A5A5E, highLight: 0x8E8E93, highDark: 0x8E8E93)

    /// Surface and border of the one attention row per view.
    public static let attentionSurface = dynamic(light: 0xFFF4EA, dark: 0x33271A)
    public static let attentionBorder = dynamic(light: 0xFFD9B8, dark: 0x5C4320, highLight: 0xC55300, highDark: 0xFFA056)
    public static let attentionBody = dynamic(light: 0x6B4A2B, dark: 0xFFD9B8, highLight: 0x4A3018, highDark: 0xFFE9D6)

    /// Diff line backgrounds.
    public static let addedSurface = dynamic(light: 0xE6F7EA, dark: 0x183A22)
    public static let removedSurface = dynamic(light: 0xFFECEC, dark: 0x3F1C1D)

    /// One color in light, dark and their Increase Contrast variants.
    struct Pair {
        var light: UInt32
        var dark: UInt32
        var highLight: UInt32?
        var highDark: UInt32?

        func value(for name: NSAppearance.Name) -> UInt32 {
            switch name {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: highLight ?? light
            case .accessibilityHighContrastDarkAqua: highDark ?? dark
            default: light
            }
        }
    }

    static func dynamic(light: UInt32, dark: UInt32, highLight: UInt32? = nil, highDark: UInt32? = nil) -> Color {
        let pair = Pair(light: light, dark: dark, highLight: highLight, highDark: highDark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let name = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) ?? .aqua
            return NSColor(rgb: pair.value(for: name))
        })
    }
}

private extension NSColor {
    convenience init(rgb: UInt32) {
        self.init(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}
