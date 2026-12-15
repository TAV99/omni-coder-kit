/// Something that cannot continue without the person.
public struct Attention: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var taskID: String?
    public var title: String
    public var detail: String

    public init(id: String, taskID: String?, title: String, detail: String) {
        self.id = id
        self.taskID = taskID
        self.title = title
        self.detail = detail
    }
}
