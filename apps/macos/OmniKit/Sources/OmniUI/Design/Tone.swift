import SwiftUI

/// What a color means. Hue is rationed: orange for "a person is needed", green for evidence,
/// red for failed or blocked, blue for what is active now.
public enum Tone: Sendable, Equatable {
    case neutral
    case active
    case attention
    case evidence
    case error

    /// The vivid color, for icons, dots and rings.
    public var mark: Color {
        switch self {
        case .neutral: .gray
        case .active: .blue
        case .attention: .orange
        case .evidence: .green
        case .error: .red
        }
    }

    /// The readable color, for words.
    public var text: Color {
        switch self {
        case .neutral: Palette.secondaryText
        case .active: Palette.blueText
        case .attention: Palette.orangeText
        case .evidence: Palette.greenText
        case .error: Palette.redText
        }
    }
}
