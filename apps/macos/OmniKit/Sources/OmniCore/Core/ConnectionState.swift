import Foundation

/// The app's link to Omni Core.
public enum ConnectionState: Codable, Sendable, Equatable {
    case connected
    /// Showing the snapshot taken at `snapshotAt` while reconnecting.
    case reconnecting(attempt: Int, snapshotAt: Date)
    case offline(reason: String)

    /// Commands need a live Core; the UI disables them otherwise and says why.
    public var acceptsCommands: Bool { self == .connected }
}
