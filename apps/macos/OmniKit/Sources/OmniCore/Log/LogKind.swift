/// What kind of event a log entry records.
public enum LogKind: String, Codable, Sendable, CaseIterable {
    case run, plan, approval, dispatch, command, fileRead, skill, proposal, error, attention, note, quota, check
}
