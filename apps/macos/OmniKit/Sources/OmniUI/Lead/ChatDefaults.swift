import Foundation
import OmniCore

/// The Lead and team last picked for a project's conversations, so a new one is ready to type in.
struct ChatDefaults: Codable, Equatable, Sendable {
    let lead: CoreIPC.LeadRequirement
    /// Nil lets the team step choose.
    var team: String?

    private static func key(_ project: String) -> String { "omni.native.chat." + project }

    static func load(project: String, from store: UserDefaults = .standard) -> ChatDefaults? {
        store.data(forKey: key(project)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    func save(project: String, in store: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        store.set(data, forKey: Self.key(project))
    }

    /// The saved Lead, else the first CLI that is ready, else Codex CLI.
    static func lead(saved: CoreIPC.LeadRequirement?, status: CoreIPC.CLIStatusReport?) -> CoreIPC.LeadRequirement {
        saved ?? .init(provider: status?.rows.first { $0.state == .ready }?.provider ?? .codex, model: "")
    }

    /// A picked team talks through its own Lead: Core refuses a conversation led by another one.
    static func lead(of team: [CoreIPC.Agent]?) -> CoreIPC.LeadRequirement? {
        team?.first { $0.role == .lead }.map { .init(provider: $0.provider, model: $0.model ?? "", effort: $0.effort ?? "") }
    }

    /// Why the picked CLI cannot answer yet, or nil. An unfinished check says nothing.
    static func warning(_ runtime: Runtime, status: CoreIPC.CLIStatusReport?) -> String? {
        guard let status, status.hasChecked, let row = status.row(runtime) else { return nil }
        switch row.state {
        case .ready, .unknown: return nil
        case .signedOut: return "\(runtime.displayName) chưa đăng nhập."
        case .notInstalled: return "\(runtime.displayName) chưa cài."
        }
    }
}
