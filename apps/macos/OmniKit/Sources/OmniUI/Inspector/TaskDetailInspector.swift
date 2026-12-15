import OmniCore
import SwiftUI

/// A working agent: the steps of its turn, the files it touched, its calls, and its live log.
struct TaskDetailInspector: View {
    let model: AppModel
    let task: SquadTask
    let openFullLog: () -> Void

    var body: some View {
        InspectorPane(title: task.title, subtitle: "\(task.id) · \(task.role) · \(ModelName.display(task.model)) · lần chạy \(task.attempt)") {
            StatusLabel(task.state)
            if model.desktop != nil {
                CoreTaskFacts(model: model, task: task)
                SteerSection(model: model, task: task)
                QuotaSection(model: model, taskID: task.id)
            } else {
                steps
                files
            }
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Lệnh gọi").bold()
                Text("Qua gói thuê bao của \(task.runtime.displayName). Hạn mức còn lại: không rõ.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            log
        } actions: {
            Button("Mở log đầy đủ", action: openFullLog)
            if let turn = model.desktop?.turns.first(where: { $0.taskId == task.id && !$0.stopping }) {
                TurnControls(model: model, turn: turn).disabled(!model.canSendCommands)
            } else if model.desktop == nil, task.state.isRunning {
                Button("Dừng lượt này") { Task { await model.stopTurn(taskID: task.id) } }
                    .disabled(model.canSendCommands == false)
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Lượt này").bold()
            ForEach(TurnSteps(task).steps, id: \.title) { step in
                Label {
                    HStack {
                        Text(step.title)
                        Spacer()
                        Text(stepStatus(step)).foregroundStyle(step.state == .done ? Tone.evidence.text : step.state == .running ? Tone.active.text : Palette.secondaryText)
                    }
                } icon: {
                    switch step.state {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .running: Image(systemName: "ellipsis.circle.fill").foregroundStyle(.blue)
                    case .todo: Image(systemName: "circle").foregroundStyle(Palette.stageTodo)
                    }
                }
                .font(.callout)
                .accessibilityLabel("\(step.title), \(step.state == .done ? "xong" : step.state == .running ? "đang chạy" : "chưa tới")")
            }
        }
    }

    /// The step's state as a word, with its detail when it has one: "xong · 6 tệp".
    private func stepStatus(_ step: TurnSteps.Step) -> String {
        let word = switch step.state {
        case .done: "xong"
        case .running: "đang chạy"
        case .todo: "chưa tới"
        }
        return step.detail.isEmpty ? word : "\(word) · \(step.detail)"
    }

    private var files: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Metrics.md, verticalSpacing: Metrics.sm) {
            GridRow {
                Text("Đã đọc").foregroundStyle(Palette.secondaryText)
                Text(task.filesRead.isEmpty ? "chưa có" : task.filesRead.joined(separator: "\n")).monospaced()
            }
            GridRow {
                Text("Đề xuất").foregroundStyle(Palette.secondaryText)
                Text(task.draft.map { $0.files.map(\.path).joined(separator: "\n") } ?? "chưa có").monospaced()
            }
            GridRow {
                Text("Đã ghi").foregroundStyle(Palette.secondaryText)
                Text("0 tệp · Core chỉ đề xuất")
            }
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private var log: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Log gần nhất").bold()
            ForEach(model.recentLog(role: task.role, limit: 6)) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.at, format: .dateTime.hour().minute().second()).foregroundStyle(Palette.secondaryText)
                    Text(entry.text)
                }
                .monospaced()
                .font(.callout)
            }
        }
        .textSelection(.enabled)
    }
}

/// Owner and executor, attempts, and what Core supplied to each finished turn.
/// Supplied inputs are not proof that a model read them; quota stays unknown.
struct CoreTaskFacts: View {
    let model: AppModel
    let task: SquadTask

    var body: some View {
        let node = model.desktop?.graph?.nodes.first { $0.id == task.id }
        let records = (model.desktop?.telemetry ?? []).filter { $0.taskID == task.id }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Metrics.md, verticalSpacing: Metrics.sm) {
            row("Phụ trách", node?.owner ?? task.role)
            row("Đang chạy bởi", node?.executor ?? task.role)
            if let wave = node?.wave { row("Đợt", String(wave)) }
            row("Lần bắt đầu", node?.attempt.map(String.init) ?? "không rõ")
            if node?.reused == true { row("Checkpoint", "dùng lại, không gọi CLI mới") }
            if let reason = node?.reason { row("Lý do thử lại", FailureReason.title(reason)) }
            row("Được ghi", task.scope.propose.isEmpty ? "không" : task.scope.propose.joined(separator: "\n"), mono: true)
            row("Đã ghi vào repo", "0 tệp · Core chỉ đề xuất")
        }
        .font(.callout)
        .textSelection(.enabled)
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Các lượt đã xong").bold()
            if records.isEmpty {
                Text("Chưa có lượt nào kết thúc.").font(.callout).foregroundStyle(Palette.secondaryText)
            }
            ForEach(records) { record in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(record.executor) · \(record.provider?.displayName ?? "CLI") · \(record.model ?? "model mặc định của CLI") · \(Duration.milliseconds(record.elapsedMs).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))")
                    Text("Đã cung cấp: \(record.inputFiles.isEmpty ? "không có tệp" : record.inputFiles.joined(separator: ", "))")
                        .monospaced(!record.inputFiles.isEmpty).foregroundStyle(Palette.secondaryText)
                    if !record.skills.isEmpty {
                        Text("Skills: \(record.skills.joined(separator: ", "))").foregroundStyle(Palette.secondaryText)
                    }
                }
                .font(.callout)
                .textSelection(.enabled)
            }
            Text("Tệp được cung cấp không chứng minh model đã đọc. Hạn mức còn lại: không rõ.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    private func row(_ title: String, _ value: String, mono: Bool = false) -> some View {
        GridRow {
            Text(title).foregroundStyle(Palette.secondaryText)
            Text(value).monospaced(mono)
        }
    }
}
