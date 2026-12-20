import OmniCore
import SwiftUI

/// B2 Stage 1: the Lead's delegation, folded into one line in the thread. Expanded, it lists one
/// line per agent; each line opens that agent in the Subagents pane without leaving the thread.
struct DelegationCluster: View {
    let model: AppModel
    let deck: AgentDeck
    let open: (String) -> Void

    var body: some View {
        DisclosureGroup(isExpanded: expanded) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                ForEach(deck.cards) { card in
                    Button { open(card.cardId) } label: {
                        HStack(spacing: Metrics.sm) {
                            Image(systemName: AgentCardRow.symbol(card.status))
                                .foregroundStyle(AgentCardRow.tone(card.status).text)
                            Text(line(card))
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").foregroundStyle(Palette.secondaryText)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Mở agent này ở khung Subagents")
                }
            }
            .font(.callout)
            .padding(.leading, Metrics.sm)
            .overlay(alignment: .leading) {
                Rectangle().fill(Palette.secondaryText.opacity(0.3)).frame(width: 1)
            }
            .padding(.top, Metrics.xs)
        } label: {
            HStack(spacing: Metrics.sm) {
                HStack(spacing: -8) {
                    ForEach(deck.cards.prefix(4)) { SubagentAvatar(card: $0) }
                }
                Text(SubagentRoster.clusterTitle(deck)).lineLimit(1)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func line(_ card: CoreIPC.AgentCard) -> String {
        let name = card.isReviewer ? "Reviewer" : card.executor
        let task = card.taskId.map { " · \($0)" } ?? ""
        return "\(name)\(task) · \(AgentCardRow.status(card.status))"
    }

    /// Kept in the model by run, so a refresh or tab switch keeps it open.
    private var expanded: Binding<Bool> {
        let key = "\(deck.runID)/delegation"
        return Binding(get: { model.expandedCards.contains(key) },
                       set: { if $0 { model.expandedCards.insert(key) } else { model.expandedCards.remove(key) } })
    }
}
