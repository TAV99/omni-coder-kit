/// Which skills, MCP servers and plugins one role may use.
public struct RolePermissions: Codable, Sendable, Equatable {
    public var role: String
    public var runtime: Runtime
    public var skills: [String: Bool]
    public var mcp: [String: MCPAccess]
    public var plugins: [String: Bool]

    public init(role: String, runtime: Runtime, skills: [String: Bool], mcp: [String: MCPAccess], plugins: [String: Bool]) {
        self.role = role
        self.runtime = runtime
        self.skills = skills
        self.mcp = mcp
        self.plugins = plugins
    }

    /// Plugins are Claude Code packages; other runtimes cannot load them.
    public static func supportsPlugins(on runtime: Runtime) -> Bool { runtime == .claude }
}
