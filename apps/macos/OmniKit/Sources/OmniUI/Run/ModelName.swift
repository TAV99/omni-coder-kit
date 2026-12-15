import OmniCore

/// Product names for model ids and runtimes, as people say them.
public enum ModelName {
    public static func display(_ id: String) -> String {
        id.split(separator: "-").map { word in
            word == "gpt" ? "GPT" : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }
}

extension Runtime {
    public var displayName: String {
        switch self {
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        case .agy: "Antigravity CLI"
        }
    }
}
