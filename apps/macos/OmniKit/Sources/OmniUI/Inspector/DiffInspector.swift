import OmniCore
import SwiftUI

/// The proposed diff, file by file. Nothing here is applied.
struct DiffInspector: View {
    let model: AppModel
    @State private var selectedPath: String?

    private var files: [FileChange] {
        model.tasks.compactMap(\.draft).flatMap(\.files)
    }

    private var waitingTasks: [SquadTask] { model.tasks.filter { $0.state == .reviewPassed } }

    var body: some View {
        InspectorPane(title: "Diff đề xuất", subtitle: "chưa áp dụng") {
            VStack(spacing: 0) {
                ForEach(files, id: \.path) { file in
                    Button {
                        selectedPath = file.path
                    } label: {
                        HStack {
                            Text(file.path).monospaced().lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            Text("+\(file.added)").foregroundStyle(Tone.evidence.text)
                            Text("−\(file.removed)").foregroundStyle(Tone.error.text)
                        }
                        .font(.callout)
                        .padding(.vertical, 5)
                        .padding(.horizontal, Metrics.sm)
                        .contentShape(.rect)
                        .background(selectedPath == file.path ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            if let file = files.first(where: { $0.path == selectedPath }) {
                DiffText(diff: file.diff)
            }
            Text("Chấp nhận chỉ lưu patch. Repo chưa đổi.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
        } actions: {
            if model.run?.stage == .accept {
                Button("Từ chối") { Task { for task in waitingTasks { await model.reject(taskID: task.id) } } }
                    .disabled(waitingTasks.isEmpty || model.canSendCommands == false)
                Button("Chấp nhận đề xuất") { Task { for task in waitingTasks { await model.accept(taskID: task.id) } } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(waitingTasks.isEmpty || model.canSendCommands == false)
            }
        }
        .onAppear { selectedPath = selectedPath ?? files.first?.path }
    }
}

/// Diff lines on tinted rows; selectable so lines can be copied.
struct DiffText: View {
    let diff: String

    var body: some View {
        // Code never wraps: long lines scroll sideways, as in an editor.
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : String(line))
                        .monospaced()
                        .font(.callout)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Metrics.sm)
                        .background(background(for: line))
                }
            }
            .textSelection(.enabled)
        }
        .scrollIndicators(.automatic)
        .clipShape(.rect(cornerRadius: Metrics.rowRadius))
        .overlay { RoundedRectangle(cornerRadius: Metrics.rowRadius).strokeBorder(.separator) }
    }

    private func background(for line: Substring) -> Color {
        if line.hasPrefix("+") { return Palette.addedSurface }
        if line.hasPrefix("-") { return Palette.removedSurface }
        return .clear
    }
}
