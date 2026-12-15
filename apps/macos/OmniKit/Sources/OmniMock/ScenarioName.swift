/// Starting points of the Atlas Store story. Each one replays the earlier part instantly.
public enum ScenarioName: String, CaseIterable, Sendable {
    /// Plan waits for approval; after it, T2 stops on a 503.
    case atlasMain = "atlas-main"
    /// T2 is interrupted and waits for an explicit retry.
    case retry
    /// The review of T1 fails with two must-fix findings.
    case reviewFail = "review-fail"
    /// Core restarts while T1 drafts.
    case coreRestart = "core-restart"
    /// The link to Core drops and comes back.
    case offline
    /// Both proposals passed review and wait at Accept, then Ship.
    case ship
}
