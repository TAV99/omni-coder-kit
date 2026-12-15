import AppKit
import OmniCore
import SwiftUI

/// One event with its raw output, which is what the CLI printed.
struct EventInspector: View {
    let entry: LogEntry
    let openTask: (String) -> Void
    let taskID: String?

    var body: some View {
        InspectorPane(title: entry.kind.title, subtitle: "\(entry.actor.displayName) · \(entry.at.formatted(date: .omitted, time: .standard))") {
            Text(entry.text).fixedSize(horizontal: false, vertical: true)
            if let raw = entry.raw {
                Text(raw)
                    .monospaced()
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Metrics.md)
                    .background(.quinary, in: .rect(cornerRadius: Metrics.rowRadius))
            }
            if entry.kind == .error {
                Text("Omni không tự thử lại. Tác vụ chờ bạn quyết định.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
        } actions: {
            Button("Sao chép") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.raw ?? entry.text, forType: .string)
            }
            if let taskID {
                Button("Mở \(taskID)") { openTask(taskID) }
            }
        }
    }
}
