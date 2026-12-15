/// File globs a task may read, may propose changes to, and must never read.
public struct Scope: Codable, Sendable, Equatable {
    public var read: [String]
    public var propose: [String]
    public var denied: [String]

    public init(read: [String], propose: [String], denied: [String]) {
        self.read = read
        self.propose = propose
        self.denied = denied
    }
}
