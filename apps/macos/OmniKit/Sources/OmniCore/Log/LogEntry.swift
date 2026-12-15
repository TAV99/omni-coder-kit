import Foundation

/// One line in the activity log, ordered by Core's sequence number.
public struct LogEntry: Codable, Sendable, Equatable, Identifiable {
    public var seq: UInt64
    public var at: Date
    public var actor: LogActor
    public var kind: LogKind
    public var text: String
    public var raw: String?

    public var id: UInt64 { seq }

    public init(seq: UInt64, at: Date, actor: LogActor, kind: LogKind, text: String, raw: String? = nil) {
        self.seq = seq
        self.at = at
        self.actor = actor
        self.kind = kind
        self.text = text
        self.raw = raw
    }
}
