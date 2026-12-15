import OmniCore
import SwiftUI

/// P10: the open steering proposal. Before and after are shown whole; only Accept applies it.
struct SteeringInspector: View {
    let model: AppModel
    let gate: CoreIPC.Gate

    var body: some View {
        let task = gate.taskId.flatMap { model.store.tasks[$0] }
        InspectorPane(title: "Đổi chỉ dẫn \(gate.taskId ?? "")",
                      subtitle: "\(task?.title ?? "Tác vụ chưa bắt đầu") · Lead đề xuất, bạn quyết định") {
            InstructionBlock(title: "Chỉ dẫn hiện tại", text: gate.before ?? "")
            InstructionBlock(title: "Lead đề xuất", text: gate.after ?? "")
            Text("Chấp nhận chỉ đổi chỉ dẫn của tác vụ này. Phạm vi tệp, worker và phụ thuộc giữ nguyên. Checkpoint của tác vụ này và các tác vụ phụ thuộc bị bỏ; test và review vẫn chạy lại cho cả ứng viên. Từ chối giữ chỉ dẫn cũ.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            if let problem = model.desktop?.steeringDecisionProblem {
                Label(problem, systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text).font(.callout)
            }
        } actions: {
            Button("Từ chối") { decide(false) }
                .disabled(!model.canSendCommands)
            Button("Chấp nhận") { decide(true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canSendCommands)
        }
    }

    private func decide(_ accept: Bool) {
        guard let request = gate.requestId else { return }
        Task { await model.decideSteering(requestID: request, version: gate.version, accept: accept) }
    }
}

struct InstructionBlock: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(title).bold()
            Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Suggest a new instruction for one unstarted task. Chat stays advisory; this is the only way.
struct SteerSection: View {
    let model: AppModel
    let task: SquadTask
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let desktop = model.desktop
        let pending = desktop?.pendingSteer.flatMap { $0.taskID == task.id ? $0 : nil }
        let outcome = desktop?.steerOutcome.flatMap { $0.taskID == task.id ? $0 : nil }
        let eligible = desktop?.steeringTasks.contains(task.id) == true
        if eligible || pending != nil || outcome != nil {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Đổi chỉ dẫn").bold()
                if let outcome { Text(outcome.summary).font(.callout).foregroundStyle(Palette.secondaryText) }
                if let pending {
                    Text(pending.text).textSelection(.enabled)
                    if let problem = pending.problem {
                        Label(problem, systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text).font(.callout)
                    }
                    HStack {
                        Button("Gửi lại") { Task { await model.steer(taskID: task.id, text: pending.text) } }
                            .disabled(!model.canSendCommands)
                        Button("Bỏ yêu cầu này") { Task { await model.discardPendingSteer() } }
                    }
                } else if desktop?.steeringBusy == true {
                    Text("Đang có một yêu cầu đổi chỉ dẫn chờ Lead đề xuất. Mỗi lúc chỉ một yêu cầu.")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                } else if eligible && editing {
                    TextEditor(text: $text)
                        .font(.body)
                        .frame(minHeight: 72, maxHeight: 160)
                        .focused($focused)
                        .accessibilityLabel("Chỉ dẫn bạn muốn thêm hoặc đổi")
                    Text("\(text.utf8.count)/\(PendingSteer.maxTextBytes) byte · Lead viết lại chỉ dẫn, bạn xem trước rồi mới áp dụng. Nếu tác vụ bắt đầu trước khi Lead kịp đề xuất, yêu cầu hết hạn và chỉ dẫn cũ được giữ.")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                    HStack {
                        Button("Huỷ") { editing = false }
                            .keyboardShortcut(.cancelAction)
                        Button("Gửi cho Lead") { send() }
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(!PendingSteer.fits(text) || !model.canSendCommands)
                    }
                } else if eligible {
                    Button("Đề xuất thay đổi…") {
                        editing = true
                        focused = true
                    }
                    .disabled(!model.canSendCommands || desktop?.gate != nil)
                    .help("Chỉ cho tác vụ chưa bắt đầu trong run tương tác có điều phối")
                }
            }
            .onChange(of: task.id) { editing = false; text = "" }
        }
    }

    private func send() {
        let value = text
        Task {
            if await model.steer(taskID: task.id, text: value) {
                editing = false
                text = ""
            }
        }
    }
}
