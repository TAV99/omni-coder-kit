import OmniCore
import SwiftUI

/// What the right pane of the run's AI Lead tab shows.
enum LeadPaneMode: String, CaseIterable, Identifiable {
    case subagents, lead
    var id: Self { self }
    var title: String { self == .subagents ? "Subagents" : "Lead" }
}

/// B2 Stage 1: the right pane beside the Lead thread. A roster of every delegated agent, and one
/// agent's history in place, so the Lead conversation on the left never moves.
struct SubagentsPane: View {
    let model: AppModel
    @Binding var mode: LeadPaneMode
    /// The card shown in detail. Nil shows the roster.
    @Binding var selection: String?
    let links: CardLinks

    var body: some View {
        VStack(spacing: 0) {
            Picker("Khung bên phải", selection: $mode) {
                ForEach(LeadPaneMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, Metrics.inspectorPadding)
            .padding(.vertical, Metrics.sm)
            Divider()
            switch mode {
            case .lead: LeadInspector(model: model)
            case .subagents: subagents
            }
        }
    }

    @ViewBuilder
    private var subagents: some View {
        if let deck = model.desktop?.agents, !deck.cards.isEmpty {
            if let selection, let card = deck.cards.first(where: { $0.cardId == selection }) {
                SubagentDetail(model: model, deck: deck, row: row(card), links: links, back: { self.selection = nil })
            } else {
                SubagentRosterView(sections: SubagentRoster.sections(deck: deck, waiting: waiting, started: started),
                                   lead: deck.lead, open: { selection = $0 })
            }
        } else {
            ContentUnavailableView("Chưa giao việc", systemImage: "person.2",
                                   description: Text("Khi Lead giao tác vụ, mỗi worker và reviewer hiện ở đây cùng trạng thái và thời gian chạy."))
        }
    }

    private func row(_ card: CoreIPC.AgentCard) -> SubagentRoster.Row {
        SubagentRoster.row(card, waiting: waiting, started: started)
    }

    /// Tasks with a worker question or a review finding the person has to decide.
    private var waiting: Set<String> {
        let questions = (model.desktop?.workerQuestions ?? []).map(\.taskId)
        let findings = (model.desktop?.gate?.findings ?? []).map(\.taskId)
        return Set(questions + findings)
    }

    /// Start times come from events already loaded in the log; an unloaded event shows no timer.
    private var started: (Int64) -> Date? {
        let log = model.store.log
        return { seq in
            guard seq > 0 else { return nil }
            return log.first { $0.seq == UInt64(seq) }?.at
        }
    }
}

/// View 1: agents grouped by state, four signals per row.
struct SubagentRosterView: View {
    let sections: [SubagentRoster.Section]
    let lead: String
    let open: (String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.lg) {
                Text("\(lead) đã giao việc. Chọn một agent để xem lịch sử của nó; hội thoại Lead vẫn ở bên trái.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        Text(section.group.title(count: section.rows.count))
                            .font(.callout.bold())
                            .foregroundStyle(section.group == .needsYou ? Tone.attention.text : Palette.secondaryText)
                        ForEach(section.rows) { row in
                            Button { open(row.id) } label: { SubagentRowView(row: row) }
                                .buttonStyle(.plain)
                                .accessibilityHint("Mở lịch sử của agent này")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Metrics.inspectorPadding)
        }
    }
}

/// Avatar with a provider marker, name, one-line status, timer.
struct SubagentRowView: View {
    let row: SubagentRoster.Row

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.sm) {
            SubagentAvatar(card: row.card)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).bold().lineLimit(1)
                Text(row.subtitle).font(.callout).foregroundStyle(Palette.secondaryText).lineLimit(1)
                if let route = row.route {
                    Text(route).font(.caption).foregroundStyle(Palette.secondaryText).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: Metrics.xs)
            SubagentTimer(timing: row.timing)
        }
        .padding(.vertical, Metrics.xs)
        .padding(.horizontal, Metrics.sm)
        .contentShape(.rect)
        .background(Palette.secondaryText.opacity(0.06), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }
}

/// A role glyph tinted by status, with the provider's initial when Core observed one.
struct SubagentAvatar: View {
    let card: CoreIPC.AgentCard

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(systemName: card.isReviewer ? "checkmark.seal.fill" : "person.crop.circle.fill")
                .font(.title2)
                .foregroundStyle(AgentCardRow.tone(card.status).text)
            if let initial {
                Text(initial)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 12, height: 12)
                    .background(Palette.secondaryText, in: .circle)
                    .offset(x: 3, y: 3)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
    }

    private var initial: String? {
        guard let attempt = card.attempts.last, let provider = attempt.provider ?? attempt.configuredProvider,
              let first = provider.first else { return nil }
        return String(first).uppercased()
    }
}

/// Ticks locally while running; shows the settled length, a dash for reuse, nothing when unknown.
struct SubagentTimer: View {
    let timing: SubagentRoster.Timing

    var body: some View {
        Group {
            switch timing {
            case .running(let since):
                Text(timerInterval: since...Date.distantFuture, countsDown: false)
                    .foregroundStyle(Tone.active.text)
            default:
                if let label = timing.label { Text(label).foregroundStyle(Palette.secondaryText) }
            }
        }
        .font(.callout)
        .monospacedDigit()
        .accessibilityLabel(accessibility)
    }

    private var accessibility: String {
        switch timing {
        case .running: "Đang chạy"
        case .finished(let ms): "Chạy \(AttemptView.duration(ms))"
        case .reused: "Dùng lại checkpoint"
        case .none: ""
        }
    }
}

/// View 2: one agent in place. Read-only history; controls stay in Tasks.
struct SubagentDetail: View {
    let model: AppModel
    let deck: AgentDeck
    let row: SubagentRoster.Row
    let links: CardLinks
    let back: () -> Void
    @State private var workspaces: CoreIPC.TaskWorkspaces?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Metrics.sm) {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                    .help("Về danh sách Subagents")
                    .accessibilityLabel("Về danh sách Subagents")
                SubagentAvatar(card: row.card)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name).bold().lineLimit(1)
                    if let route = row.route {
                        Text(route).font(.caption).foregroundStyle(Palette.secondaryText).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.inspectorPadding)
            .padding(.vertical, Metrics.sm)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.lg) {
                    HStack {
                        Text(row.subtitle).foregroundStyle(Palette.secondaryText)
                        Spacer()
                        SubagentTimer(timing: row.timing)
                    }
                    .font(.callout)
                    AgentCardRow(card: row.card, expanded: .constant(true), links: links,
                                 proposals: proposals, receipts: receipts, dialogue: dialogue, runID: deck.runID,
                                 loadDiff: { [runID = deck.runID] in await model.taskDiff(runID: runID, seq: $0, path: $1) })
                    activity
                    Text("Chỉ là lịch sử. Dừng, giao lại hay sửa vẫn làm ở Tác vụ theo trạng thái hiện tại của Core.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Metrics.inspectorPadding)
            }
        }
        .task(id: workspaceKey) {
            let runID = deck.runID
            guard model.desktop?.canReadTaskWorkspaces == true, row.card.taskId != nil else { workspaces = nil; return }
            if let fresh = await model.taskWorkspaces(runID: runID), fresh.id == runID, deck.runID == runID { workspaces = fresh }
        }
    }

    /// The agent's own events from the loaded log, newest last.
    @ViewBuilder
    private var activity: some View {
        let entries = model.store.log.filter { $0.actor == .role(name: row.card.executor) }.suffix(40)
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text("Hoạt động").bold()
            if entries.isEmpty {
                Text("Chưa có sự kiện nào của agent này trong nhật ký đã tải.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            ForEach(entries) { entry in
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Text(entry.at, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                        .foregroundStyle(Palette.secondaryText)
                    Text(entry.text).textSelection(.enabled)
                }
                .font(.callout)
            }
            Button("Xem tất cả ở Hoạt động", action: links.openActivity)
                .buttonStyle(.link)
                .font(.callout)
        }
    }

    private var workspaceKey: String {
        "\(deck.runID)/\(row.card.cardId)/\(row.card.attempts.filter { $0.state == "completed" }.count)"
    }

    private var proposals: [CoreIPC.TaskWorkspace] {
        guard let task = row.card.taskId, let workspaces, workspaces.id == deck.runID, workspaces.enabled else { return [] }
        return workspaces.items.filter { $0.taskId == task }
    }

    private var receipts: [ArtifactReceiptRow] {
        guard let task = row.card.taskId else { return [] }
        return (model.desktop?.artifactReceipts ?? []).filter { $0.taskID == task }
    }

    private var dialogue: [CoreIPC.WorkerDialogueItem] {
        guard let task = row.card.taskId, let items = model.desktop?.workerDialogue else { return [] }
        return items.filter { $0.taskId == task }
    }
}
