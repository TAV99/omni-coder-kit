/// Where an explicit retry resumes from.
public enum RetryStart: String, Codable, Sendable {
    /// Continue from the kept draft.
    case draft
    /// Discard the draft and read the context again.
    case scratch
}
