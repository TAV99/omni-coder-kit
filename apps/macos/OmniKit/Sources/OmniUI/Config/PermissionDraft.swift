import OmniCore

/// Edits to a preset's permissions before they are sent. Changes apply from each role's next turn.
public struct PermissionDraft: Equatable, Sendable {
    public let original: Preset
    public private(set) var current: Preset

    public init(_ preset: Preset) {
        original = preset
        current = preset
    }

    /// A draft whose edits are already partly made, e.g. after a server was added to both.
    public init(_ original: Preset, current: Preset) {
        self.original = original
        self.current = current
    }

    public var roles: [RolePermissions] { current.roles }

    private func index(_ role: String) -> Int? { current.roles.firstIndex { $0.role == role } }
    private func originalRole(_ role: String) -> RolePermissions? { original.roles.first { $0.role == role } }

    public mutating func setSkill(role: String, name: String, enabled: Bool) {
        guard let i = index(role) else { return }
        current.roles[i].skills[name] = enabled
    }

    /// Required and unsupported servers never change.
    public mutating func setMCP(role: String, server: String, access: MCPAccess) {
        guard let i = index(role), let old = originalRole(role)?.mcp[server],
              old.isLocked == false, old != .unsupported,
              MCPAccess.choices(original: old).contains(access) else { return }
        current.roles[i].mcp[server] = access
    }

    public mutating func setPlugin(role: String, name: String, enabled: Bool) {
        guard let i = index(role), pluginSupported(role: role) else { return }
        current.roles[i].plugins[name] = enabled
    }

    public mutating func discard() { current = original }

    public func pluginSupported(role: String) -> Bool {
        current.roles.first { $0.role == role }.map { RolePermissions.supportsPlugins(on: $0.runtime) } ?? false
    }

    public func isChanged(role: String, mcp server: String) -> Bool {
        previous(role: role, mcp: server) != current.roles.first { $0.role == role }?.mcp[server]
    }

    public func previous(role: String, mcp server: String) -> MCPAccess? { originalRole(role)?.mcp[server] }

    public func isChanged(role: String, skill: String) -> Bool {
        (originalRole(role)?.skills[skill] ?? false) != (current.roles.first { $0.role == role }?.skills[skill] ?? false)
    }

    public func isChanged(role: String, plugin: String) -> Bool {
        (originalRole(role)?.plugins[plugin] ?? false) != (current.roles.first { $0.role == role }?.plugins[plugin] ?? false)
    }

    /// Changes in role order, then skills, MCP servers and plugins, each sorted by name.
    public var changes: [PermissionChange] {
        var result: [PermissionChange] = []
        for role in current.roles {
            guard let old = originalRole(role.role) else { continue }
            for name in role.skills.keys.sorted() where role.skills[name] != old.skills[name] {
                result.append(.skill(role: role.role, name: name, enabled: role.skills[name] ?? false))
            }
            for name in role.mcp.keys.sorted() where role.mcp[name] != old.mcp[name] {
                result.append(.mcp(role: role.role, server: name, access: role.mcp[name] ?? .none))
            }
            for name in role.plugins.keys.sorted() where role.plugins[name] != old.plugins[name] {
                result.append(.plugin(role: role.role, name: name, enabled: role.plugins[name] ?? false))
            }
        }
        return result
    }

    public func roles(usingSkill name: String) -> [String] {
        current.roles.filter { $0.skills[name] == true }.map(\.role)
    }

    public func roles(usingMCP name: String) -> [String] {
        current.roles.filter { [.read, .readOnly, .write, .required].contains($0.mcp[name] ?? .none) }.map(\.role)
    }

    public func roles(usingPlugin name: String) -> [String] {
        current.roles.filter { $0.plugins[name] == true }.map(\.role)
    }
}

extension MCPAccess {
    public var title: String {
        switch self {
        case .none: "Tắt"
        case .readOnly: "Chỉ đọc"
        case .read: "Đọc"
        case .write: "Đọc và ghi"
        case .required: "Bắt buộc"
        case .unsupported: "—"
        }
    }

    /// What a pop-up offers. A read-only server never offers write.
    public static func choices(original: MCPAccess) -> [MCPAccess] {
        switch original {
        case .readOnly: [.none, .readOnly]
        case .required: [.required]
        case .unsupported: [.unsupported]
        default: [.none, .read, .write]
        }
    }
}

/// The Add MCP sheet's fields. The secret stays in memory for this mock; nothing is written to Keychain yet.
public struct NewMCPServer: Equatable, Sendable {
    public var name: String
    public var command: String
    public var secret = ""

    public init(name: String = "", command: String = "", secret: String = "") {
        self.name = name
        self.command = command
        self.secret = secret
    }

    public var isValid: Bool {
        name.trimmingCharacters(in: .whitespaces).isEmpty == false
            && command.trimmingCharacters(in: .whitespaces).isEmpty == false
    }

    public func isValid(existing: [String]) -> Bool {
        isValid && existing.contains(name.trimmingCharacters(in: .whitespaces)) == false
    }
}
