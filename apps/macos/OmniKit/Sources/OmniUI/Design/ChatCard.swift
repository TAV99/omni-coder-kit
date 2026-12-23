import SwiftUI

/// The one card style of a conversation: hand-over, plan, decisions and result.
private struct ChatCard: ViewModifier {
    let label: String

    func body(content: Content) -> some View {
        content
            .padding(Metrics.contentPadding / 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.secondaryText.opacity(0.06), in: .rect(cornerRadius: Metrics.groupRadius))
            .overlay { RoundedRectangle(cornerRadius: Metrics.groupRadius).strokeBorder(.quaternary) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }
}

/// The message box under a conversation, before and during a run.
private struct ComposerBox: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Metrics.lg)
            .padding(.top, Metrics.lg)
            .padding(.bottom, Metrics.sm)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: Metrics.groupRadius))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.groupRadius)
                    .strokeBorder(isFocused ? Color.accentColor.opacity(0.5) : Palette.secondaryText.opacity(0.25))
            }
            .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            .contentShape(.rect)
    }
}

/// The round arrow that sends a message.
struct SendButton: View {
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(isEnabled ? Color.accentColor : Palette.secondaryText.opacity(0.35), in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

extension View {
    func chatCard(_ label: String) -> some View { modifier(ChatCard(label: label)) }
    func composerBox(isFocused: Bool) -> some View { modifier(ComposerBox(isFocused: isFocused)) }
    /// ⌘↩ decides in the inspector. In a conversation it is how people send text, so a card never answers to it.
    func decisionShortcut() -> some View { modifier(DecisionShortcut()) }
}

private struct DecisionShortcut: ViewModifier {
    @Environment(\.isChatCard) private var isChatCard

    func body(content: Content) -> some View {
        content.keyboardShortcut(isChatCard ? nil : KeyboardShortcut(.return, modifiers: .command))
    }
}

extension EnvironmentValues {
    /// An inspector form shown as a card of the conversation.
    @Entry var isChatCard = false
}
