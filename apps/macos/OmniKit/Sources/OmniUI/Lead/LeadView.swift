import OmniCore
import SwiftUI

/// The conversation with the AI Lead and the decisions you made, in order.
struct LeadView: View {
    let model: AppModel
    var workspace: WorkspaceModel?
    var openRun: (Int64) -> Void = { _ in }
    var showTasks: () -> Void = {}
    var links = CardLinks()
    var openAgent: ((String) -> Void)? = nil

    private var messages: [LogEntry] {
        model.store.log.filter { entry in
            switch entry.actor {
            case .lead: true
            case .you: entry.kind == .note || entry.kind == .approval
            default: false
            }
        }
    }

    var body: some View {
        if let thread = model.conversation {
            ConversationView(model: model, thread: thread, workspace: workspace, openRun: openRun, showTasks: showTasks, links: links, openAgent: openAgent)
        } else {
            legacy
        }
    }

    /// Older Cores: the inbox projected from events, with the original composer.
    private var legacy: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.lg) {
                if let deck = model.desktop?.agents, !deck.cards.isEmpty {
                    AgentCardsGroup(model: model, deck: deck, links: links)
                }
                if let exchanges = model.desktop?.lead {
                    if exchanges.isEmpty {
                        Text("Bạn chưa hỏi Lead câu nào.").foregroundStyle(Palette.secondaryText)
                    }
                    ForEach(exchanges) { LeadExchangeRow(exchange: $0) }
                } else {
                    if messages.isEmpty {
                        Text("AI Lead chưa nói gì.").foregroundStyle(Palette.secondaryText)
                    }
                    ForEach(messages) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Text(entry.actor.displayName).bold())  \(Text(entry.at, format: .dateTime.hour().minute()).foregroundStyle(Palette.secondaryText))")
                            Text(entry.text).textSelection(.enabled)
                            if let raw = entry.raw, entry.actor == .you {
                                Text(raw).foregroundStyle(Palette.secondaryText).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.vertical, Metrics.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(model.desktop == nil
                     ? "Tin nhắn đi vào lượt tiếp theo của Lead. Lượt đang chạy không bị đổi hướng."
                     : "Câu hỏi chỉ để tham khảo. Lead trả lời không duyệt hay sửa kế hoạch; dùng Yêu cầu sửa kế hoạch cho việc đó.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.horizontal, Metrics.contentPadding)
                    .padding(.top, Metrics.sm)
                LeadComposer(model: model)
            }
            .background(.bar)
        }
    }
}

/// One question and its delivery state. The answer is provider text, shown as untrusted.
struct LeadExchangeRow: View {
    let exchange: LeadExchange

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text("Bạn · #\(exchange.id)").bold()
                Spacer()
                Label(title, systemImage: symbol).foregroundStyle(tone.text).font(.callout)
            }
            Text(exchange.question).textSelection(.enabled)
            if let answer = exchange.answer {
                VStack(alignment: .leading, spacing: 2) {
                    Text(exchange.state == .failed ? "Lead không trả lời được" : "AI Lead · văn bản từ CLI").font(.callout).foregroundStyle(Palette.secondaryText)
                    Text(answer).textSelection(.enabled)
                }
                .padding(.leading, Metrics.lg)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch exchange.state {
        case .queued: "Đang chờ gửi"
        case .delivered: "Lead đã nhận"
        case .answered: "Đã trả lời"
        case .failed: "Trả lời lỗi"
        case .undelivered: "Không gửi được"
        }
    }

    private var symbol: String {
        switch exchange.state {
        case .queued: "clock"
        case .delivered: "tray.and.arrow.down"
        case .answered: "checkmark.bubble"
        case .failed: "exclamationmark.bubble"
        case .undelivered: "xmark.circle"
        }
    }

    private var tone: Tone {
        switch exchange.state {
        case .queued, .delivered: .active
        case .answered: .evidence
        case .failed: .error
        case .undelivered: .neutral
        }
    }
}

/// Plan versions and your decisions, from the log.
struct LeadInspector: View {
    let model: AppModel

    var body: some View {
        let plans = model.store.log.filter { $0.actor == .lead && $0.kind == .plan }
        let decisions = model.store.log.filter { $0.actor == .you && $0.kind == .approval }
        InspectorPane(title: "AI Lead", subtitle: model.run.map { "Kế hoạch hiện tại: v\(model.desktop?.plan?.version ?? $0.planVersion)" }) {
            section("Các phiên bản kế hoạch", plans)
            section("Quyết định của bạn", decisions)
            // Every stage reaches this tab, so the report stays readable before approval and after the run ends.
            if model.desktop?.canReadExecutionReport == true, model.desktop?.facts.mode != .rehearse {
                ExecutionUsageSection(model: model)
            }
        }
    }

    private func section(_ title: String, _ entries: [LogEntry]) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text(title).bold()
            if entries.isEmpty {
                Text("Chưa có.").foregroundStyle(Palette.secondaryText)
            }
            ForEach(entries) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.at, format: .dateTime.hour().minute()).monospaced().foregroundStyle(Palette.secondaryText)
                    Text(entry.text)
                }
                .font(.callout)
            }
        }
    }
}
