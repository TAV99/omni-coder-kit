/// One edit in the permission matrix. Applies from the next turn.
public enum PermissionChange: Codable, Sendable, Equatable {
    case skill(role: String, name: String, enabled: Bool)
    case mcp(role: String, server: String, access: MCPAccess)
    case plugin(role: String, name: String, enabled: Bool)
}
