/// A saved squad: one Lead, one to four workers and a reviewer, with their permissions.
public struct Preset: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var roles: [RolePermissions]

    public init(id: String, name: String, roles: [RolePermissions]) {
        self.id = id
        self.name = name
        self.roles = roles
    }
}
