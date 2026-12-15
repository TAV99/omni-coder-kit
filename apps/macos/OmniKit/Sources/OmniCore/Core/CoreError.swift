/// Errors a Core command can throw.
public enum CoreError: Error, Sendable, Equatable {
    /// Core is reconnecting or offline.
    case notConnected
    /// The command does not apply to the current state, for example a third correction.
    case invalidState(String)
    case unknownTask(String)
}
