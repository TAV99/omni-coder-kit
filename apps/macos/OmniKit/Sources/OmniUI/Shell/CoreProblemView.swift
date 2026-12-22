import AppKit
import SwiftUI

/// Shown when Core neither answers nor starts: the reason, a retry and details to send.
struct CoreProblemView: View {
    let problem: CoreProblem
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Omni chưa mở được", systemImage: "exclamationmark.triangle")
        } description: {
            Text(problem.reason)
        } actions: {
            Button("Thử lại", action: retry)
                .buttonStyle(.borderedProminent)
            Button("Sao chép chi tiết") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(problem.reason)\n\(problem.detail)", forType: .string)
            }
        }
    }
}
