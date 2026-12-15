import Foundation

/// What the app knows about Core, built only from `CoreEvent`s in `seq` order.
public struct RunStore: Sendable, Equatable {
    /// Reason shown on tasks whose turn a Core restart cut off.
    public static let restartReason = "core restarted"

    public private(set) var desktop: DesktopState?
    public private(set) var runs: [String: Run] = [:]
    public private(set) var tasks: [String: SquadTask] = [:]
    public private(set) var log: [LogEntry] = []
    public private(set) var attentions: [Attention] = []
    public private(set) var reviews: [String: Review] = [:]
    public private(set) var connection: ConnectionState = .connected
    /// While not connected, statuses on screen are as of this time.
    public private(set) var frozenAt: Date?
    /// Events skipped by a gap in `seq`.
    public private(set) var missedEvents: UInt64 = 0
    public private(set) var lastSeq: UInt64?

    public init() {}

    /// Folds one event in. Returns false when the event was a duplicate or older and was dropped.
    @discardableResult
    public mutating func apply(_ event: CoreEvent) -> Bool {
        if case .coreRestarted = event.payload {
            // A restarted Core numbers its events again, starting from this one.
        } else if let lastSeq {
            guard event.seq > lastSeq else { return false }
            missedEvents += event.seq - lastSeq - 1
        }
        lastSeq = event.seq

        switch event.payload {
        case .desktop(let state, let entries):
            if desktop?.run.id != state.run.id { log.removeAll() }
            desktop = state
            runs = [state.run.id: state.run]
            tasks = Dictionary(uniqueKeysWithValues: state.tasks.map { ($0.id, $0) })
            reviews = Dictionary(uniqueKeysWithValues: state.reviews.map { ($0.taskID, $0) })
            log.append(contentsOf: entries)
            attentions = []
        case .connection(let state):
            connection = state
            switch state {
            case .connected: frozenAt = nil
            case .reconnecting(_, let snapshotAt): frozenAt = frozenAt ?? snapshotAt
            case .offline: frozenAt = frozenAt ?? event.at
            }
        case .runUpdated(let run):
            runs[run.id] = run
        case .taskUpdated(let task):
            tasks[task.id] = task
        case .log(let entry):
            log.append(entry)
        case .attention(let attention):
            if let index = attentions.firstIndex(where: { $0.id == attention.id }) {
                attentions[index] = attention
            } else {
                attentions.append(attention)
            }
        case .reviewFinished(let review):
            reviews[review.taskID] = review
        case .coreRestarted(_, let interruptedTaskIDs):
            for id in interruptedTaskIDs {
                tasks[id]?.state = .interrupted(reason: Self.restartReason)
            }
        }
        return true
    }
}
