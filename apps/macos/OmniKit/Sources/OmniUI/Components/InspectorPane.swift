import SwiftUI

/// Inspector layout: a title block, scrolling content, and a fixed action bar at the bottom.
struct InspectorPane<Content: View, Actions: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions
    @Environment(\.coreAcceptsCommands) private var coreAcceptsCommands

    @Environment(\.isChatCard) private var isChatCard

    var body: some View {
        if isChatCard { card } else { pane }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(title).font(isChatCard ? .headline : .title3).bold()
            if let subtitle {
                Text(subtitle).font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }

    /// The same form inside the conversation, which already scrolls.
    private var card: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            heading
            content
            if Actions.self != EmptyView.self {
                Divider()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Metrics.md) { actions }
                    VStack(alignment: .leading, spacing: Metrics.sm) { actions }
                }
                .controlSize(.large)
            }
        }
        .chatCard(title)
    }

    private var pane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.inspectorBlock) {
                heading
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Metrics.inspectorPadding)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                if coreAcceptsCommands == false {
                    Label("Lệnh cần kết nối Core. Lựa chọn của bạn được giữ.", systemImage: "bolt.horizontal.circle")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Metrics.inspectorPadding)
                        .padding(.top, Metrics.md)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Metrics.sm) {
                        Spacer(minLength: 0)
                        actions
                    }
                    VStack(alignment: .trailing, spacing: Metrics.sm) {
                        actions
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .controlSize(.large)
                .padding(.horizontal, Metrics.inspectorPadding)
                .padding(.vertical, Metrics.xl)
            }
            .background(.bar)
        }
    }
}

extension InspectorPane where Actions == EmptyView {
    init(title: String, subtitle: String?, @ViewBuilder content: () -> Content) {
        self.init(title: title, subtitle: subtitle, content: content, actions: { EmptyView() })
    }
}
