import OmniCore
import SwiftUI

/// Read, propose and denied globs as a definition list. Globs are machine text, so mono.
struct ScopeGrid: View {
    let scope: Scope

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Metrics.md, verticalSpacing: Metrics.sm) {
            row("Được đọc", scope.read)
            row("Đề xuất cho", scope.propose.isEmpty ? [] : scope.propose, empty: "Chỉ đọc")
            row("Không được đọc", scope.denied)
        }
        .font(.callout)
    }

    private func row(_ label: String, _ globs: [String], empty: String = "—") -> some View {
        GridRow {
            Text(label).foregroundStyle(Palette.secondaryText)
            if globs.isEmpty {
                Text(empty)
            } else {
                Text(globs.joined(separator: "\n")).monospaced().textSelection(.enabled)
            }
        }
    }
}
