import OmniCore

/// The three groups of the task list: what is moving or stuck, what waits, what is finished.
public struct TaskGroups: Equatable, Sendable {
    public var working: [SquadTask] = []
    public var waiting: [SquadTask] = []
    public var done: [SquadTask] = []

    public init(_ tasks: [SquadTask]) {
        for task in tasks {
            switch task.state {
            case .running, .interrupted, .needsYou, .reviewFailed: working.append(task)
            case .waiting: waiting.append(task)
            case .proposed, .reviewPassed, .accepted, .rejected, .cancelled: done.append(task)
            }
        }
    }
}
