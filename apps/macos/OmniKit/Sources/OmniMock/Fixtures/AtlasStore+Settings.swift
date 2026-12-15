import OmniCore

extension AtlasStore {
    public static let skillNames = ["om-plan", "om-think", "om-cook", "om-check", "om-fix", "oauth-provider", "impeccable", "om-ship", "karpathy-guidelines"]
    public static let mcpNames = ["omni_dual", "context7", "github", "playwright"]
    /// What skills:doctor found in the sample project.
    public static let extensionIssues: [String: ExtensionIssue] = ["oauth-provider": .sourceGone, "playwright": .notStarting]
    public static let pluginNames = ["impeccable", "superpowers"]

    private static func skills(_ on: [String]) -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: skillNames.map { ($0, on.contains($0)) })
    }

    /// The "Squad web" preset as the Quyền matrix shows it.
    public static let squadWeb = Preset(id: "squad-web", name: "Squad web", roles: [
        RolePermissions(role: "AI Lead", runtime: .codex, skills: skills(["om-plan", "om-think"]),
                        mcp: ["omni_dual": .required, "context7": .read, "github": .readOnly, "playwright": .unsupported], plugins: [:]),
        RolePermissions(role: "Auth", runtime: .claude, skills: skills(["om-cook", "om-check", "om-fix", "oauth-provider"]),
                        mcp: ["omni_dual": .required, "context7": .read, "github": .none, "playwright": .none],
                        plugins: ["impeccable": true, "superpowers": false]),
        RolePermissions(role: "UI", runtime: .agy, skills: skills(["om-cook", "om-check", "om-fix", "impeccable"]),
                        mcp: ["omni_dual": .required, "context7": .read, "github": .unsupported, "playwright": .unsupported], plugins: [:]),
        RolePermissions(role: "Reviewer", runtime: .codex, skills: skills(["om-check", "impeccable"]),
                        mcp: ["omni_dual": .required, "context7": .none, "github": .readOnly, "playwright": .unsupported], plugins: [:]),
    ])

    /// Quota is never guessed: every provider reports it as unknown.
    public static let providers = [
        ProviderStatus(runtime: .codex, installed: true, authenticated: true, modelsAvailable: 2, modelsTotal: 2, paidAPIEnabled: false, quota: .unknown),
        ProviderStatus(runtime: .claude, installed: true, authenticated: true, modelsAvailable: 2, modelsTotal: 2, paidAPIEnabled: false, quota: .unknown),
        ProviderStatus(runtime: .agy, installed: true, authenticated: true, modelsAvailable: 1, modelsTotal: 2, paidAPIEnabled: false, quota: .unknown),
    ]
}
