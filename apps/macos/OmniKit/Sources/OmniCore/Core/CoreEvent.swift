import Foundation

/// One ordered event from Core. `seq` increases by one per event on a connection.
public struct CoreEvent: Codable, Sendable, Equatable {
    public var seq: UInt64
    public var at: Date
    public var payload: Payload

    public init(seq: UInt64, at: Date, payload: Payload) {
        self.seq = seq
        self.at = at
        self.payload = payload
    }

    public enum Payload: Codable, Sendable, Equatable {
        case desktop(state: DesktopState, entries: [LogEntry])
        case connection(state: ConnectionState)
        case runUpdated(run: Run)
        case taskUpdated(task: SquadTask)
        case log(entry: LogEntry)
        case attention(attention: Attention)
        case reviewFinished(review: Review)
        /// Core restarted; these tasks' turns were cut off and nothing restarts on its own.
        case coreRestarted(at: Date, interruptedTaskIDs: [String])
    }
}
