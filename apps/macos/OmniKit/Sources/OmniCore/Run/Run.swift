import Foundation

/// One goal handed to the squad.
public struct Run: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var projectID: String
    public var goal: String
    public var mode: RunMode
    public var stage: Stage
    public var planVersion: Int
    public var startedAt: Date
    public var taskIDs: [String]

    public init(id: String, projectID: String, goal: String, mode: RunMode, stage: Stage, planVersion: Int, startedAt: Date, taskIDs: [String]) {
        self.id = id
        self.projectID = projectID
        self.goal = goal
        self.mode = mode
        self.stage = stage
        self.planVersion = planVersion
        self.startedAt = startedAt
        self.taskIDs = taskIDs
    }
}
