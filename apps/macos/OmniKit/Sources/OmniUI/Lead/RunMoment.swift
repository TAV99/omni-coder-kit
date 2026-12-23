import OmniCore

/// Where a run belongs: under the hand-over that started it, and on screen in its conversation.
enum RunPlace {
    enum Row: Identifiable {
        case step(HandoverTalk.Row)
        case run(Int64)

        var id: String {
            switch self {
            case .step(let row): String(row.id)
            case .run: "run"
            }
        }
    }

    /// The talk with the run in its place, as one list: a step that moves from below the run to above it
    /// stays the same row.
    static func rows(_ steps: [HandoverTalk.Row], run: Int64?, anchor: Int64?) -> [Row] {
        guard let run else { return steps.map(Row.step) }
        let anchor = anchor ?? .max
        return steps.filter { $0.id <= anchor }.map(Row.step) + [.run(run)] + steps.filter { $0.id > anchor }.map(Row.step)
    }

    /// The talk step the run's rows follow. Nil when that step is on a page not loaded yet.
    static func anchor(of run: Int64, in entries: [CoreIPC.DiscoveryEntry], runs: [CoreIPC.DiscoveryLinkedRun]?) -> Int64? {
        let parents = Dictionary((runs ?? []).map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })
        var root = run
        while let parent = parents[root] ?? nil, parent < root { root = parent }
        return entries.last { $0.op == "design_start_plan" && $0.runId == root }?.version
    }

    /// Whether the run on display is the one this conversation is on. An older run has its own page.
    static func shows(run: Int64, parent: Int64?, in snapshot: CoreIPC.DiscoverySnapshot) -> Bool {
        guard let current = snapshot.currentRun else { return false }
        return run == current || (run > current && owns(run: run, parent: parent, in: snapshot))
    }

    /// A retry started here is not listed until the conversation is read again, but its parent is.
    static func owns(run: Int64, parent: Int64?, in snapshot: CoreIPC.DiscoverySnapshot) -> Bool {
        let linked = Set((snapshot.runs ?? []).map(\.id) + [snapshot.runId].compactMap(\.self))
        return linked.contains(run) || parent.map(linked.contains) == true
    }

    /// What the window shows when the displayed run changes. A run page the person opened stays a run page.
    static func selection(run: Int64, parent: Int64?, from current: SidebarItem?, open: CoreIPC.DiscoverySnapshot?,
                          thread known: Int64?) -> SidebarItem {
        if case .run = current { return .run(String(run)) }
        if case .thread(let id) = current, let open, open.thread == id, owns(run: run, parent: parent, in: open) {
            return .thread(id)
        }
        return known.map(SidebarItem.thread) ?? .run(String(run))
    }
}

/// What the conversation shows at the end of a run: progress, one decision, or how it ended.
enum RunMoment: Equatable {
    case planning, working
    /// A question, lookup or graph change waits in its own row of the talk.
    case asking
    case plan, correction, steering
    case recovery(String?)
    case result, accepted, rejected
    /// Failed, interrupted or cancelled. Only the person starts it again.
    case stopped

    init(status: String, gate: CoreIPC.Gate?, stage: Stage, isRejected: Bool, hasTasks: Bool) {
        self = if ["failed", "interrupted", "cancelled"].contains(status) { .stopped }
        else if let gate {
            switch gate.kind {
            case "plan": .plan
            case "correction": .correction
            case "recovery": .recovery(gate.taskId)
            case "steering": .steering
            default: .asking
            }
        } else {
            switch stage {
            case .accept: isRejected ? .rejected : .result
            case .ship: .accepted
            default: hasTasks ? .working : .planning
            }
        }
    }

    @MainActor
    init?(_ model: AppModel) {
        guard let run = model.run, let desktop = model.desktop else { return nil }
        self.init(status: desktop.status, gate: desktop.gate, stage: run.stage,
                  isRejected: desktop.candidateRejected, hasTasks: !model.tasks.isEmpty)
    }

    var needsPerson: Bool {
        switch self {
        case .plan, .correction, .steering, .recovery, .result, .stopped: true
        case .planning, .working, .asking, .accepted, .rejected: false
        }
    }
}

/// One line of progress: who is working, or which check runs.
enum RunProgressText {
    static func line(status: String, stage: Stage, tasks: [SquadTask], validation: Validation, reviewer: String?) -> String {
        if status == "cancelling" { return "Đang hủy" }
        let done = tasks.filter { [.proposed, .reviewPassed, .accepted].contains($0.state) }.count
        let count = tasks.isEmpty ? nil : "\(done)/\(tasks.count) tác vụ xong"
        if status == "paused" { return ["Đang tạm dừng", count].compactMap(\.self).joined(separator: " · ") }
        if tasks.isEmpty { return "Lead đang lập kế hoạch" }
        let again = validation.revalidating
        if validation.build == .running { return again ? "Đang build lại sau khi sửa" : "Đang build" }
        if validation.tests == .running { return again ? "Đang chạy lại test sau khi sửa" : "Đang chạy test" }
        var names: [String] = []
        for task in tasks where task.state.isRunning && !names.contains(task.role) { names.append(task.role) }
        if !names.isEmpty { return [names.joined(separator: ", ") + " đang làm", count].compactMap(\.self).joined(separator: " · ") }
        if stage == .check { return "\(reviewer ?? "Reviewer") đang kiểm lại" }
        return ["Đội đang làm", count].compactMap(\.self).joined(separator: " · ")
    }
}
