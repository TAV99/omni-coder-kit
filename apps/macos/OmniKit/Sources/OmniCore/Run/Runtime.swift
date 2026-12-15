/// The CLI that runs an agent.
public enum Runtime: String, Codable, Sendable, CaseIterable {
    case codex
    case claude
    case agy
}
