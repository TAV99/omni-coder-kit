/// A role's access to one MCP server. Write tools are enforced by Core.
public enum MCPAccess: String, Codable, Sendable {
    case none
    case readOnly
    case read
    case write
    case required
    case unsupported

    /// Required servers cannot be switched off.
    public var isLocked: Bool { self == .required }
}
