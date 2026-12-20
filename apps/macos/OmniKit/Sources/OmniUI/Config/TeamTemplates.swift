import OmniCore

/// Ready-made multi-model teams for a new preset. A template fills roles, CLIs and
/// permissions; models start at each CLI's default, and each worker's files are left
/// for the person, because Core requires an editor's exact paths.
struct TeamTemplate: Identifiable, Equatable, Sendable {
    struct Member: Equatable, Sendable {
        let name: String
        let role: CoreIPC.Role
        let provider: Runtime
    }

    let id: String
    let title: String
    /// A valid preset name to suggest: letters, numbers and spaces only.
    let presetName: String
    let members: [Member]

    var leadProvider: Runtime { members.first { $0.role == .lead }!.provider }
    var runtimes: [Runtime] {
        members.map(\.provider).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    static let all: [TeamTemplate] = [
        TeamTemplate(id: "codex-claude", title: "Codex dẫn · Claude làm · Codex duyệt", presetName: "Codex dẫn Claude làm", members: [
            Member(name: "Lead", role: .lead, provider: .codex),
            Member(name: "Worker", role: .worker, provider: .claude),
            Member(name: "Reviewer", role: .reviewer, provider: .codex),
        ]),
        TeamTemplate(id: "claude-codex-agy", title: "Claude dẫn · Codex + AGY làm · Claude duyệt", presetName: "Claude dẫn Codex AGY làm", members: [
            Member(name: "Lead", role: .lead, provider: .claude),
            Member(name: "Worker Codex", role: .worker, provider: .codex),
            Member(name: "Worker AGY", role: .worker, provider: .agy),
            Member(name: "Reviewer", role: .reviewer, provider: .claude),
        ]),
        TeamTemplate(id: "codex-only", title: "Một CLI · Codex làm cả ba vai", presetName: "Chỉ Codex", members: [
            Member(name: "Lead", role: .lead, provider: .codex),
            Member(name: "Worker", role: .worker, provider: .codex),
            Member(name: "Reviewer", role: .reviewer, provider: .codex),
        ]),
    ]

    /// The team this template starts. Opened from a Lead conversation, the Lead keeps that
    /// conversation's model and effort, as Core requires.
    func team(lead: CoreIPC.LeadRequirement?) -> [CoreIPC.Agent] {
        members.map { member in
            var agent = CoreIPC.Agent(name: member.name, role: member.role, provider: member.provider,
                                      permission: member.role == .worker ? .edit : .prompt)
            if member.role == .lead, let lead, lead.provider == member.provider {
                if !lead.model.isEmpty { agent.model = lead.model }
                if !lead.effort.isEmpty { agent.effort = lead.effort }
            }
            return agent
        }
    }

    /// Why this template cannot start a preset now, or nil. A missing check blocks nothing.
    func unavailable(lead: CoreIPC.LeadRequirement?, status: CoreIPC.CLIStatusReport?) -> String? {
        if let lead, lead.provider != leadProvider {
            return "Lead của hội thoại dùng \(lead.provider.displayName)"
        }
        guard let status, status.hasChecked else { return nil }
        for runtime in runtimes {
            guard let row = status.row(runtime) else { continue }
            switch row.state {
            case .ready: continue
            case .signedOut: return "\(runtime.displayName) chưa đăng nhập"
            case .notInstalled: return "\(runtime.displayName) chưa cài"
            case .unknown: return "\(runtime.displayName) chưa rõ trạng thái"
            }
        }
        return nil
    }
}
