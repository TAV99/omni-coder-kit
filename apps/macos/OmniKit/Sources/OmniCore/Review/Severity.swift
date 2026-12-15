/// How serious a review finding is.
public enum Severity: String, Codable, Sendable {
    case mustFix
    case suggestion
}
