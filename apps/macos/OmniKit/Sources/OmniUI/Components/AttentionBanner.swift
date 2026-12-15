import OmniCore
import SwiftUI

/// The one row per view that says the run needs the person, what to do, and what did not change.
struct AttentionBanner: View {
    let attention: Attention

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.lg) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(attention.title).bold()
                Text(attention.detail).foregroundStyle(Palette.attentionBody)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, Metrics.lg)
        .padding(.horizontal, Metrics.xl)
        .background(Palette.attentionSurface, in: .rect(cornerRadius: Metrics.attentionRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.attentionRadius).strokeBorder(Palette.attentionBorder)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
    }
}
