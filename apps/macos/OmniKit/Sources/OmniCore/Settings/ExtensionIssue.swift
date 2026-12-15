/// A problem with an installed skill, MCP server or plugin, as `omni skills:doctor` reports it.
public enum ExtensionIssue: String, Codable, Sendable, Equatable {
    /// The skill's source repository or path no longer exists.
    case sourceGone
    /// The MCP server's command exits before it answers.
    case notStarting
}
