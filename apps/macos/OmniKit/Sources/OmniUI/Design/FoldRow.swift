import SwiftUI

/// A plain button row, not a DisclosureGroup: the whole row answers, accessibility presses included.
struct FoldRow: View {
    let title: String
    let detail: String
    @Binding var isOpen: Bool
    var blocked = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).font(.callout).foregroundStyle(blocked ? Tone.error.text : Palette.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue("\(isOpen ? "Đang mở" : "Đang đóng"), \(detail)")
    }
}
