import Foundation
import OmniCore

/// Source coordinates come from hunk headers, never from the row's screen position.
struct ReviewDiff: Identifiable {
    struct Line: Equatable {
        let text: String
        var old: Int?
        var new: Int?
    }

    struct Row: Equatable {
        var left: Line?
        var right: Line?
    }

    let path: String
    let lines: [Line]
    var id: String { path }

    /// Core staged exactly the candidate files against this parent. The receipt
    /// is usable only while Core reports that the branch still points to its tip.
    static func branch(_ git: CoreIPC.GitStatus?, runID: String?, reviewedDigest: String?) -> String? {
        guard let git, git.state == "committed", String(git.id) == runID,
              let digest = git.digest, digest == reviewedDigest,
              let name = git.branch, let base = git.baseHead, let tip = git.commit else { return nil }
        return "\(name) · \(Digest.short(base)) → \(Digest.short(tip))"
    }

    init(path: String, patch: String) {
        self.path = path
        var old: Int?
        var new: Int?
        var result: [Line] = []
        for raw in patch.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            guard let marker = raw.first else { continue }
            var line = Line(text: String(raw))
            if raw.hasPrefix("@@ ") {
                let parts = raw.split(separator: " ")
                func start(_ index: Int, _ sign: Character) -> Int? {
                    guard parts.indices.contains(index), parts[index].first == sign,
                          let n = parts[index].dropFirst().split(separator: ",").first.flatMap({ Int($0) }),
                          n >= 0, n < Int.max - patch.utf8.count else { return nil }
                    return n
                }
                old = start(1, "-")
                new = start(2, "+")
            } else if let before = old, let after = new {
                if marker == "-" || marker == " " {
                    line.old = before
                    old = before + 1
                }
                if marker == "+" || marker == " " {
                    line.new = after
                    new = after + 1
                }
            }
            result.append(line)
        }
        lines = result
    }

    /// Pair consecutive removals with additions, leaving gaps for uneven replacements.
    func rows(split: Bool, query: String) -> [Row] {
        var rows: [Row] = []
        var nextRemoval: Int?
        for line in lines {
            if !split || (line.old == nil && line.new == nil) {
                rows.append(Row(left: line))
                nextRemoval = nil
            } else if line.new == nil {
                if nextRemoval == nil { nextRemoval = rows.count }
                rows.append(Row(left: line))
            } else if line.old == nil {
                if let index = nextRemoval {
                    rows[index].right = line
                    nextRemoval = index + 1 < rows.count ? index + 1 : nil
                } else {
                    rows.append(Row(right: line))
                }
            } else {
                rows.append(Row(left: line, right: line))
                nextRemoval = nil
            }
        }
        if query.isEmpty || path.localizedCaseInsensitiveContains(query) { return rows }
        return rows.filter {
            $0.left?.text.localizedCaseInsensitiveContains(query) == true ||
            $0.right?.text.localizedCaseInsensitiveContains(query) == true
        }
    }
}
