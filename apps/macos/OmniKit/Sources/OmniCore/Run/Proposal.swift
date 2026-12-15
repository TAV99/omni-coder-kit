/// A scoped text proposal. In this phase Core never applies it.
public struct Proposal: Codable, Sendable, Equatable {
    public var files: [FileChange]
    public var applied: Bool

    public init(files: [FileChange], applied: Bool = false) {
        self.files = files
        self.applied = applied
    }
}
