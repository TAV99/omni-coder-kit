import Foundation
import Observation
import OmniCore

/// One agent of the squad as the Team page edits it.
public struct TeamMember: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable { case lead, worker, reviewer }

    public var role: String
    public var kind: Kind
    public var runtime: Runtime
    public var model: String
    public var id: String { role }
}

/// Team, permissions and providers. Team edits stay in the app until Core has a save command.
@Observable
@MainActor
public final class ConfigModel {
    public var team: [TeamMember]
    public private(set) var savedTeam: [TeamMember]
    public var permissions: PermissionDraft
    public let providers: [ProviderStatus]
    public var paidAPI: [Runtime: Bool]
    public let skillNames: [String]
    public private(set) var mcpNames: [String]
    public let pluginNames: [String]
    /// Health problems by skill, MCP or plugin name.
    public let issues: [String: ExtensionIssue]
    public let presetName: String
    private let presetID: String

    public init(preset: Preset, providers: [ProviderStatus], skillNames: [String], mcpNames: [String], pluginNames: [String], issues: [String: ExtensionIssue] = [:]) {
        let team = preset.roles.enumerated().map { index, role in
            TeamMember(role: role.role,
                       kind: index == 0 ? .lead : index == preset.roles.count - 1 ? .reviewer : .worker,
                       runtime: role.runtime,
                       model: ModelChoice.subscription[role.runtime]?.first ?? "")
        }
        self.team = team
        savedTeam = team
        permissions = PermissionDraft(preset)
        self.providers = providers
        paidAPI = Dictionary(uniqueKeysWithValues: providers.map { ($0.runtime, $0.paidAPIEnabled) })
        self.skillNames = skillNames
        self.mcpNames = mcpNames
        self.pluginNames = pluginNames
        self.issues = issues
        presetName = preset.name
        presetID = preset.id
    }

    // MARK: Team

    public var leadChanged: Bool { team.first { $0.kind == .lead } != savedTeam.first { $0.kind == .lead } }
    public var teamChanged: Bool { team != savedTeam }
    private var workerCount: Int { team.count { $0.kind == .worker } }
    public var canAddWorker: Bool { workerCount < 4 }
    public var canRemoveWorker: Bool { workerCount > 1 }

    public func addWorker() {
        guard canAddWorker else { return }
        var number = workerCount + 1
        while team.contains(where: { $0.role == "Worker \(number)" }) { number += 1 }
        let index = team.lastIndex { $0.kind == .worker }.map { $0 + 1 } ?? 1
        team.insert(TeamMember(role: "Worker \(number)", kind: .worker, runtime: .claude, model: "claude-sonnet"), at: index)
    }

    /// Keeps at least one worker; the Lead and the reviewer are never removed.
    public func removeWorkers(named roles: Set<String>) {
        for role in roles where canRemoveWorker {
            team.removeAll { $0.role == role && $0.kind == .worker }
        }
    }

    public func saveTeam() { savedTeam = team }
    public func discardTeam() { team = savedTeam }

    public static func models(for runtime: Runtime) -> [String] { ModelChoice.subscription[runtime] ?? [] }

    // MARK: Extensions

    public func addMCP(_ server: NewMCPServer) {
        let name = server.name.trimmingCharacters(in: .whitespaces)
        guard server.isValid(existing: mcpNames) else { return }
        mcpNames.append(name)
        var preset = permissions.original
        var current = permissions.current
        for i in preset.roles.indices {
            preset.roles[i].mcp[name] = MCPAccess.none
            current.roles[i].mcp[name] = MCPAccess.none
        }
        permissions = PermissionDraft(preset, current: current)
    }

    /// Sends the permission changes; on success they become the saved state.
    public func applyPermissions(using model: AppModel) async {
        let changes = permissions.changes
        guard changes.isEmpty == false else { return }
        let sent = await model.updatePermissions(presetID: presetID, changes: changes)
        if sent { permissions = PermissionDraft(permissions.current) }
    }
}

