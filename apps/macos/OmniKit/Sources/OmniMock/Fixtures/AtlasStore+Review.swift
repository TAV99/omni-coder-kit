import OmniCore

extension AtlasStore {
    public static let nonceFinding = Finding(id: "F1", severity: .mustFix, title: "Thiếu kiểm tra nonce khi đổi token Apple", path: "src/auth/providers/apple.ts", line: 58)
    public static let renameFinding = Finding(id: "F2", severity: .mustFix, title: "Đổi tên signInWithEmail làm vỡ 3 nơi gọi", path: "src/auth/session.ts", line: 21)
    public static let issuerFinding = Finding(id: "F3", severity: .suggestion, title: "Tách hằng số APPLE_ISSUER ra cấu hình", path: "src/auth/providers/apple.ts", line: 12)

    public static func failedReview(attempt: Int) -> Review {
        Review(taskID: "T1", verdict: .fail, findings: [nonceFinding, renameFinding, issuerFinding], correctionAttempt: attempt)
    }

    public static func passedReview(attempt: Int) -> Review {
        Review(taskID: "T1", verdict: .pass, findings: [issuerFinding], correctionAttempt: attempt)
    }
}
