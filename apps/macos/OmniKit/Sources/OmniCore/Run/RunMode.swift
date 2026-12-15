/// Whether a run calls real providers or replays a local rehearsal.
public enum RunMode: String, Codable, Sendable {
    case rehearsal
    case real
}
