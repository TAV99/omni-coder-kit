/// Remaining provider quota. Unknown is shown as unknown, never guessed.
public enum Quota: Codable, Sendable, Equatable {
    case unknown
    case known(remaining: Int)
}
