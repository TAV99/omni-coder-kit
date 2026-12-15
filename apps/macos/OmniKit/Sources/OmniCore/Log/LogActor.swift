/// Who produced a log entry.
public enum LogActor: Codable, Sendable, Equatable {
    case you
    case lead
    case role(name: String)
    case omni
}
