/// Where a task stands. Applied, tested and released are not states: Core only proposes.
public enum TaskState: Codable, Sendable, Equatable {
    case waiting
    case running(step: String)
    case interrupted(reason: String)
    case needsYou
    case proposed
    case reviewPassed
    case reviewFailed
    case accepted
    case rejected
    case cancelled

    public var isRunning: Bool {
        if case .running = self { true } else { false }
    }

    /// True when the task cannot move on without a decision from the person.
    public var needsYou: Bool {
        switch self {
        case .interrupted, .needsYou, .reviewFailed: true
        default: false
        }
    }
}
