import OmniCore
import SwiftUI

/// One task: who does it, where it may propose changes, its state, and its live log when opened.
struct TaskRow: View {
    let task: SquadTask
    let log: [LogEntry]
    let openFullLog: () -> Void
    @State private var isExpanded = false

    /// Only the chevron opens the log; a click anywhere else on the row selects the task.
    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.xs) {
                Button {
                    withAnimation(.snappy) { isExpanded.toggle() }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .foregroundStyle(Palette.secondaryText)
                        .frame(width: 14, height: 14)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Ẩn log của \(task.id)" : "Hiện log của \(task.id)")
                ViewThatFits(in: .horizontal) {
                    wideLabel
                    compactLabel
                }
            }
            .padding(.vertical, 3)
            if isExpanded {
                logPanel.padding(.leading, 18)
            }
        }
    }

    private var logPanel: some View {
            VStack(alignment: .leading, spacing: 3) {
                if log.isEmpty {
                    Text("Chưa có hoạt động.").foregroundStyle(Palette.secondaryText)
                }
                ForEach(log) { entry in
                    HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                        Text(entry.at, format: .dateTime.hour().minute().second())
                            .foregroundStyle(Palette.secondaryText)
                        Text(entry.text)
                    }
                    .monospaced()
                    .font(.callout)
                }
                HStack(spacing: Metrics.lg) {
                    Text("Đọc \(task.filesRead.count) tệp")
                    Text("Ghi 0 tệp")
                    Spacer()
                    Button("Mở toàn bộ log", action: openFullLog).buttonStyle(.link)
                }
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
                .padding(.top, Metrics.xs)
            }
            .textSelection(.enabled)
            .padding(Metrics.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quinary, in: .rect(cornerRadius: Metrics.rowRadius))
    }

    private var who: String {
        "\(task.role) · \(ModelName.display(task.model)) · \(task.runtime.displayName)"
    }

    private var scopeText: some View {
        Text(task.scope.propose.first ?? "chỉ đọc")
            .font(.callout)
            .monospaced(task.scope.propose.isEmpty == false)
            .foregroundStyle(Palette.secondaryText)
    }

    /// Wide windows: scope and state in aligned columns.
    private var wideLabel: some View {
        HStack(spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title).fontWeight(.medium).lineLimit(1)
                Text(who).font(.callout).foregroundStyle(Palette.secondaryText).lineLimit(1)
            }
            .fixedSize()
            Spacer(minLength: Metrics.md)
            scopeText.frame(width: 140, alignment: .leading)
            StatusLabel(task.state).frame(width: 130, alignment: .trailing)
        }
    }

    /// Narrow windows: scope moves under the metadata, state stays on the right.
    private var compactLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: 1) {
                Text(task.title).fontWeight(.medium)
                Text(who).font(.callout).foregroundStyle(Palette.secondaryText)
                scopeText
            }
            Spacer(minLength: Metrics.sm)
            StatusLabel(task.state).fixedSize()
        }
    }
}
