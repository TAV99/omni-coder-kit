import OmniCore
import SwiftUI

/// Where a card leads. Every destination is an existing, authorized run view.
struct CardLinks {
    var openTask: (String) -> Void = { _ in }
    var openGraph: (String) -> Void = { _ in }
    var openActivity: () -> Void = {}
    /// Opens the new-run sheet for a separately reviewed job (P13 requires_new_run).
    var newRun: () -> Void = {}
    /// P14: opens a reviewed note editor prefilled with a Lead draft. Nil without project memory.
    var saveNote: ((String) -> Void)? = nil
}

/// The work the Lead delegated: one compact card per task plus the reviewer.
/// History only. Commands stay in Tasks, where they resolve against the live snapshot.
struct AgentCardsGroup: View {
    let model: AppModel
    let deck: AgentDeck
    let links: CardLinks
    /// Scrolls to a card by card ID.
    var reveal: (String) -> Void = { _ in }
    /// F: file statistics of completed attempts. Reloaded when another task completes.
    @State private var workspaces: CoreIPC.TaskWorkspaces?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(deck.lead) đã giao việc").bold()
                Spacer()
                Text(summary).font(.callout).foregroundStyle(Palette.secondaryText)
            }
            ForEach(deck.cards) { card in
                AgentCardRow(card: card, expanded: expansion(card), links: links, lineage: lineage,
                             proposals: proposals(card), receipts: receipts(card), dialogue: dialogue(card), runID: deck.runID,
                             loadDiff: { [runID = deck.runID] in await model.taskDiff(runID: runID, seq: $0, path: $1) })
                    .id(card.cardId)
            }
            Text("Thẻ chỉ là lịch sử. Dừng, giao lại hay sửa vẫn làm ở Tác vụ theo trạng thái hiện tại của Core.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
        }
        .padding(Metrics.lg)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Việc \(deck.lead) đã giao, \(summary)")
        .task(id: workspaceKey) {
            let runID = deck.runID
            guard model.desktop?.canReadTaskWorkspaces == true else { workspaces = nil; return }
            // A late answer for another run, or after a switch, is dropped.
            if let fresh = await model.taskWorkspaces(runID: runID), fresh.id == runID, deck.runID == runID { workspaces = fresh }
        }
    }

    /// Changes with the run and with every completed attempt, including a repeated attempt on one card.
    private var workspaceKey: String {
        let completed = deck.cards.map { card in "\(card.cardId):\(card.attempts.filter { $0.state == "completed" }.count)" }
        return "\(deck.runID)/\(completed.joined(separator: ","))/\(model.desktop?.canReadTaskWorkspaces == true)"
    }

    /// Completed attempts of this card's task, from this run only.
    private func proposals(_ card: CoreIPC.AgentCard) -> [CoreIPC.TaskWorkspace] {
        guard let task = card.taskId, let workspaces, workspaces.id == deck.runID, workspaces.enabled else { return [] }
        return workspaces.items.filter { $0.taskId == task }
    }

    /// W7 receipts of this card's task completions.
    private func receipts(_ card: CoreIPC.AgentCard) -> [ArtifactReceiptRow] {
        guard let task = card.taskId else { return [] }
        return (model.desktop?.artifactReceipts ?? []).filter { $0.taskID == task }
    }

    /// Lead P4: historical private worker dialogue for this task card only (read-only).
    private func dialogue(_ card: CoreIPC.AgentCard) -> [CoreIPC.WorkerDialogueItem] {
        guard let task = card.taskId, let items = model.desktop?.workerDialogue, !items.isEmpty else { return [] }
        return items.filter { $0.taskId == task }
    }

    private var summary: String {
        let workers = deck.cards.filter { !$0.isReviewer }
        let done = workers.filter { $0.status == "completed" }.count
        let replaced = workers.filter { $0.status == "replaced" }.count
        if replaced > 0 { return "\(done)/\(workers.count - replaced) tác vụ xong · \(replaced) thẻ đã thay" }
        return "\(done)/\(workers.count) tác vụ xong"
    }

    /// Jumps to the newest card of a task ID and opens it. Replaced cards keep their own IDs.
    private func lineage(_ taskID: String) {
        guard let card = deck.cards.last(where: { $0.taskId == taskID }) else { return }
        model.expandedCards.insert("\(deck.runID)/\(card.cardId)")
        reveal(card.cardId)
    }

    /// Expansion survives refreshes and tab switches: kept in the model by run and card ID.
    private func expansion(_ card: CoreIPC.AgentCard) -> Binding<Bool> {
        let key = "\(deck.runID)/\(card.cardId)"
        return Binding(get: { model.expandedCards.contains(key) },
                       set: { if $0 { model.expandedCards.insert(key) } else { model.expandedCards.remove(key) } })
    }
}

struct AgentCardRow: View {
    let card: CoreIPC.AgentCard
    @Binding var expanded: Bool
    let links: CardLinks
    var lineage: (String) -> Void = { _ in }
    var proposals: [CoreIPC.TaskWorkspace] = []
    var receipts: [ArtifactReceiptRow] = []
    var dialogue: [CoreIPC.WorkerDialogueItem] = []
    var runID: Int64 = 0
    var loadDiff: (Int64, String) async -> AppModel.TaskDiffOutcome = { _, _ in .unavailable("") }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                if !card.dependsOn.isEmpty {
                    HStack(spacing: Metrics.xs) {
                        Text("Chờ").foregroundStyle(Palette.secondaryText)
                        ForEach(card.dependsOn, id: \.self) { id in
                            Button(id) { links.openTask(id) }
                                .buttonStyle(.link)
                                .accessibilityLabel("Mở tác vụ \(id)")
                        }
                    }
                    .font(.callout)
                }
                if let replaces = card.replaces, !replaces.isEmpty { links(title: "Thay cho", replaces) }
                if let replacedBy = card.replacedBy, !replacedBy.isEmpty { links(title: "Được thay bằng", replacedBy) }
                ForEach(Array(card.attempts.enumerated()), id: \.offset) { _, attempt in
                    AttemptView(attempt: attempt, reviewer: card.isReviewer)
                }
                if card.attempts.isEmpty {
                    Text("Chưa có lần chạy nào.").font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if !proposals.isEmpty && !hasIsolatedProposal {
                    TaskProposalSection(runID: runID, items: proposals, receipts: receipts, loadDiff: loadDiff)
                }
                // Without a readable workspace list the receipts still show, without any body.
                if proposals.isEmpty {
                    ForEach(receipts) { row in
                        Text(WorkerText.receipt(row.receipt)).font(.caption).foregroundStyle(Palette.secondaryText)
                    }
                }
                if !dialogue.isEmpty { WorkerDialogueHistoryView(items: dialogue) }
                HStack(spacing: Metrics.md) {
                    if let task = card.taskId, card.status != "replaced" {
                        Button("Mở ở Tác vụ") { links.openTask(task) }
                        if card.wave != nil { Button("Xem trong đồ thị") { links.openGraph(task) } }
                    }
                    Button("Xem Hoạt động", action: links.openActivity)
                }
                .buttonStyle(.link)
                .font(.callout)
            }
            .padding(.top, Metrics.xs)
        } label: {
            header
        }
        // Keep isolated file stats and diff actions visible without opening the attempt history.
        if hasIsolatedProposal {
            TaskProposalSection(runID: runID, items: proposals, receipts: receipts, loadDiff: loadDiff)
        }
    }

    private var hasIsolatedProposal: Bool {
        proposals.contains { $0.isolationDigest != nil }
    }

    private func links(title: String, _ ids: [String]) -> some View {
        HStack(spacing: Metrics.xs) {
            Text(title).foregroundStyle(Palette.secondaryText)
            ForEach(ids, id: \.self) { id in
                Button(id) { lineage(id) }
                    .buttonStyle(.link)
                    .monospaced()
                    .accessibilityLabel("\(title) \(id). Tới thẻ")
            }
        }
        .font(.callout)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Label(card.isReviewer ? "Reviewer" : card.taskId ?? card.cardId,
                      systemImage: card.isReviewer ? "checkmark.seal" : "person.crop.square")
                    .monospaced(!card.isReviewer)
                Spacer()
                Label(Self.status(card.status), systemImage: Self.symbol(card.status))
                    .foregroundStyle(Self.tone(card.status).text)
                    .font(.callout)
            }
            Text(detail).font(.callout).foregroundStyle(Palette.secondaryText)
            if let latest = proposals.last, latest.isolationDigest != nil {
                let changed = latest.files.filter { $0.kind != .unchanged }
                let added = changed.reduce(0) { $0 + $1.additions }
                let removed = changed.reduce(0) { $0 + $1.deletions }
                Label("Cô lập · \(latest.executor) · \(changed.count)/\(latest.files.count) tệp đổi · +\(added) −\(removed)", systemImage: "lock.shield")
                    .font(.callout).monospacedDigit().foregroundStyle(Tone.evidence.text)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = [card.owner == card.executor ? card.owner : "\(card.owner) giao cho \(card.executor)"]
        if let wave = card.wave { parts.append("đợt \(wave)") }
        if card.attempts.count > 1 { parts.append("\(card.attempts.count) lần chạy") }
        if card.reused { parts.append("dùng lại checkpoint") }
        if let version = card.graphVersion, version > 1 { parts.append("đồ thị v\(version)") }
        if let replaces = card.replaces, !replaces.isEmpty { parts.append("thay \(replaces.joined(separator: ", "))") }
        if let next = card.replacedBy, !next.isEmpty { parts.append("thay bằng \(next.joined(separator: ", "))") }
        return parts.joined(separator: " · ")
    }

    static func status(_ status: String) -> String {
        switch status {
        case "queued": "Đang chờ"
        case "running": "Đang chạy"
        case "completed": "Xong"
        case "failed": "Lỗi"
        case "blocked": "Bị chặn"
        case "cancelled": "Đã huỷ"
        case "interrupted": "Bị ngắt"
        case "approved": "Đạt"
        case "rejected": "Không đạt"
        case "needs_fix": "Cần sửa"
        case "replaced": "Đã thay"
        default: status
        }
    }

    static func symbol(_ status: String) -> String {
        switch status {
        case "running": "play.circle"
        case "completed", "approved": "checkmark.circle"
        case "failed", "rejected": "xmark.octagon"
        case "needs_fix", "blocked": "exclamationmark.triangle"
        case "cancelled", "interrupted": "stop.circle"
        case "replaced": "arrow.triangle.branch"
        default: "circle.dotted"
        }
    }

    static func tone(_ status: String) -> Tone {
        switch status {
        case "running": .active
        case "completed", "approved": .evidence
        case "failed", "rejected": .error
        case "needs_fix", "blocked", "interrupted": .attention
        default: .neutral
        }
    }
}

/// One attempt: who ran it, what was configured, what Core observed and for how long.
struct AttemptView: View {
    let attempt: CoreIPC.AgentAttempt
    let reviewer: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).bold()
                Spacer()
                Text(AgentCardRow.status(attempt.state) + (attempt.reason.map { " · \(Self.reason($0))" } ?? ""))
                    .foregroundStyle(AgentCardRow.tone(attempt.state).text)
            }
            Text("Cấu hình: \(Self.route(attempt.configuredProvider, attempt.configuredModel) ?? "không rõ")")
            Text("Đã chạy: \(observed)")
            Text(timing)
            ForEach(attempt.observations, id: \.seq) { observation in
                Text("· " + Self.observation(observation))
            }
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
        .padding(.leading, Metrics.md)
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        let round = attempt.workspaceAttempt > 0 ? " · vòng \(attempt.workspaceAttempt)" : ""
        return reviewer ? "Lượt review \(attempt.taskAttempt)\(round) · \(attempt.executor)"
                        : "Lần \(attempt.taskAttempt)\(round) · \(attempt.executor)"
    }

    private var observed: String {
        if attempt.reused { return "dùng lại checkpoint, không chạy CLI mới" }
        return Self.route(attempt.provider, attempt.model) ?? "chưa ghi nhận (diễn tập hoặc bản ghi cũ)"
    }

    private var timing: String {
        if attempt.reused { return "Không có lượt mới nên không có thời gian." }
        var parts: [String] = []
        if let turn = attempt.turnId { parts.append("lượt #\(turn)") }
        if let ms = attempt.elapsedMs {
            parts.append("\(Self.duration(ms)) cả lượt, tính cả lúc tạm dừng")
        } else if !reviewer {
            parts.append("không rõ thời gian")
        }
        return parts.isEmpty ? "Review không có thời lượng cả lượt." : parts.joined(separator: " · ").capitalizedFirst
    }

    static func route(_ provider: String?, _ model: String?) -> String? {
        guard let provider, !provider.isEmpty else { return nil }
        guard let model, !model.isEmpty else { return "\(provider) · model mặc định" }
        return "\(provider) · \(model)"
    }

    static func observation(_ o: CoreIPC.AgentObservation) -> String {
        let route = route(o.provider, o.model) ?? o.provider
        if o.skipped { return "\(route): bỏ qua, không chạy CLI (\(reason(o.outcome)))" }
        let time = o.elapsedMs.map { ", \(duration($0))" } ?? ", không rõ thời gian"
        return "\(route): \(reason(o.outcome))\(time)"
    }

    static func reason(_ value: String) -> String {
        switch value {
        case "quota": "hết hạn mức"
        case "response": "đã trả lời"
        case "timeout": "quá thời gian"
        case "invalid_output": "kết quả sai định dạng"
        case "worker_error": "worker báo lỗi"
        case "cancelled": "đã huỷ"
        case "stopped": "đã dừng"
        case "auth_required": "CLI cần đăng nhập"
        case "missing_cli": "không thấy CLI"
        case "model_unavailable": "model không dùng được"
        case "provider_error": "lỗi nhà cung cấp"
        case "incomplete": "chưa xong"
        case "refused": "bị từ chối"
        default: ExecutionText.reason(value) ?? value
        }
    }

    static func duration(_ ms: Int64) -> String {
        ms < 1000 ? "\(ms) ms" : ms < 60_000 ? String(format: "%.1f giây", Double(ms) / 1000).replacingOccurrences(of: ".", with: ",") : "\(ms / 60_000) phút \(ms % 60_000 / 1000) giây"
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
