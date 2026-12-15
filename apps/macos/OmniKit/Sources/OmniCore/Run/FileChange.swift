/// One file inside a proposal.
public struct FileChange: Codable, Sendable, Equatable {
    public var path: String
    public var added: Int
    public var removed: Int
    public var diff: String

    public init(path: String, added: Int, removed: Int, diff: String) {
        self.path = path
        self.added = added
        self.removed = removed
        self.diff = diff
    }
}
