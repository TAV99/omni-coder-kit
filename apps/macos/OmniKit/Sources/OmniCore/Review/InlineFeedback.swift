import Foundation

/// One line of the private submission identified by its completion event.
/// The enclosing correction command already binds run, gate, task and findings.
public struct InlineFeedback: Codable, Sendable, Equatable {
    public enum Side: String, Codable, Sendable { case old, new }
    public let seq: Int64
    public let path: String
    public let side: Side
    public let line: Int
    public let comment: String

    public init(seq: Int64, path: String, side: Side, line: Int, comment: String) {
        self.seq = seq
        self.path = path
        self.side = side
        self.line = line
        self.comment = comment
    }

    /// Preserve plain notes for older clients. Never silently truncate or drop a chip.
    public static func note(_ text: String, comments: [Self]) throws -> String {
        guard !comments.isEmpty else { return text }
        struct Feedback: Encodable {
            let note: String
            let comments: [InlineFeedback]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(Feedback(note: text, comments: comments)), as: UTF8.self)
    }
}
