/// An independent review of one task's proposal.
public struct Review: Codable, Sendable, Equatable {
    /// Bounded correction: after this many attempts the run stops for the person.
    public static let correctionLimit = 2

    public var taskID: String
    public var verdict: Verdict
    public var findings: [Finding]
    public var correctionAttempt: Int

    public init(taskID: String, verdict: Verdict, findings: [Finding], correctionAttempt: Int) {
        self.taskID = taskID
        self.verdict = verdict
        self.findings = findings
        self.correctionAttempt = correctionAttempt
    }

    public var mustFix: [Finding] { findings.filter { $0.severity == .mustFix } }

    public var correctionsExhausted: Bool { correctionAttempt >= Self.correctionLimit }
}
