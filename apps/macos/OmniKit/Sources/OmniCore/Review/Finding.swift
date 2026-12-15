/// One issue the reviewer raised. A general finding has no path and no line.
public struct Finding: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var severity: Severity
    public var title: String
    public var path: String?
    public var line: Int?
    public var suggestion: String?

    public init(id: String, severity: Severity, title: String, path: String? = nil, line: Int? = nil, suggestion: String? = nil) {
        self.id = id
        self.severity = severity
        self.title = title
        self.path = path
        self.line = line
        self.suggestion = suggestion
    }

    /// "path:line", "path", or nil for a general finding. Never invents a line.
    public var location: String? {
        guard let path, !path.isEmpty else { return nil }
        return line.map { "\(path):\($0)" } ?? path
    }
}
