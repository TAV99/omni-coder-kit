import Foundation

/// Short names for a run, for the toolbar and the sidebar, where the full goal is cut.
public enum RunTitle {
    /// The goal's first clause, at most `limit` characters, cut at a word.
    /// "Thêm đăng nhập bằng Apple, giữ nguyên đăng nhập bằng email." → "Thêm đăng nhập bằng Apple".
    public static func short(_ goal: String, limit: Int = 32) -> String {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let clause = trimmed.split(whereSeparator: { ",.;:—".contains($0) }).first.map(String.init) ?? trimmed
        let candidate = clause.trimmingCharacters(in: .whitespaces)
        return cut(candidate.isEmpty ? trimmed : candidate, limit: limit)
    }

    /// The whole text, at most `limit` characters, cut at a word.
    static func cut(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        var result = ""
        for word in text.split(separator: " ") {
            let next = result.isEmpty ? String(word) : result + " " + word
            if next.count > limit - 1 { break }
            result = next
        }
        return (result.isEmpty ? String(text.prefix(limit - 1)) : result) + "…"
    }
}
