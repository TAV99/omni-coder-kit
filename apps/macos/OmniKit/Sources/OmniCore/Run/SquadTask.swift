/// A unit of work assigned to one role. Named to avoid shadowing Swift's `Task`.
public struct SquadTask: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var role: String
    public var runtime: Runtime
    public var model: String
    public var attempt: Int
    public var state: TaskState
    public var scope: Scope
    public var filesRead: [String]
    public var draft: Proposal?

    public init(id: String, title: String, role: String, runtime: Runtime, model: String, attempt: Int, state: TaskState, scope: Scope, filesRead: [String], draft: Proposal?) {
        self.id = id
        self.title = title
        self.role = role
        self.runtime = runtime
        self.model = model
        self.attempt = attempt
        self.state = state
        self.scope = scope
        self.filesRead = filesRead
        self.draft = draft
    }
}
