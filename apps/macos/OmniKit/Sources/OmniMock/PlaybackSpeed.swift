/// How fast a scenario replays. Instant is for tests and previews.
public enum PlaybackSpeed: String, Sendable, CaseIterable {
    case normal
    case fast
    case instant

    public func scale(_ delay: Duration) -> Duration {
        switch self {
        case .normal: delay
        case .fast: delay / 10
        case .instant: .zero
        }
    }
}
