import OmniCore

extension AtlasStore {
    public static let authScope = Scope(read: ["src/auth/**"], propose: ["src/auth/**"], denied: [".env*", "src/payments/**"])
    public static let uiScope = Scope(read: ["src/ui/login/**", "src/styles/**"], propose: ["src/ui/login/**"], denied: [".env*", "src/payments/**"])
    public static let reviewScope = Scope(read: ["src/**"], propose: [], denied: [".env*", "src/payments/**"])

    public static func t1(_ state: TaskState, attempt: Int = 1, draft: Proposal? = nil) -> SquadTask {
        SquadTask(id: "T1", title: "Đề xuất thay đổi xác thực", role: "Auth", runtime: .claude, model: "claude-sonnet", attempt: attempt, state: state, scope: authScope, filesRead: t1FilesRead, draft: draft)
    }

    public static func t2(_ state: TaskState, attempt: Int = 1, model: String = "gemini-2.5-pro", draft: Proposal? = nil) -> SquadTask {
        SquadTask(id: "T2", title: "Đề xuất UI nút Apple", role: "UI", runtime: .agy, model: model, attempt: attempt, state: state, scope: uiScope, filesRead: [], draft: draft)
    }

    public static func review(_ state: TaskState) -> SquadTask {
        SquadTask(id: "R", title: "Review độc lập", role: "Reviewer", runtime: .codex, model: "gpt", attempt: 1, state: state, scope: reviewScope, filesRead: [], draft: nil)
    }

    public static let t1FilesRead = [
        "src/auth/session.ts", "src/auth/providers/email.ts", "src/auth/index.ts",
        "src/auth/tokens.ts", "src/auth/types.ts", "src/auth/errors.ts",
    ]

    public static let t1Proposal = Proposal(files: [
        FileChange(path: "src/auth/providers/apple.ts", added: 118, removed: 0, diff: """
        @@ 42,6 +42,11 @@
           const claims = await verifyIdentityToken(token, APPLE_ISSUER)
        +  if (claims.nonce !== expectedNonce(session)) {
        +    throw new AuthError("nonce_mismatch")
        +  }
           return toSession(claims)
        """),
        FileChange(path: "src/auth/session.ts", added: 41, removed: 12, diff: "@@ 18,4 +18,9 @@"),
        FileChange(path: "src/auth/index.ts", added: 6, removed: 1, diff: "@@ 3,2 +3,4 @@"),
        FileChange(path: "src/auth/types.ts", added: 17, removed: 8, diff: "@@ 9,8 +9,17 @@"),
    ])

    public static let t2Proposal = Proposal(files: [
        FileChange(path: "src/ui/login/AppleButton.tsx", added: 52, removed: 0, diff: "@@ 0,0 +1,52 @@"),
        FileChange(path: "src/ui/login/LoginForm.tsx", added: 12, removed: 8, diff: "@@ 30,8 +30,12 @@"),
    ])
}
