import OmniCore
import SwiftUI

/// An interrupted task: what happened, its scope, and an explicit retry with a chosen model.
struct RetryInspector: View {
    let model: AppModel
    let task: SquadTask
    @State private var choice: String?
    @State private var start = RetryStart.draft

    private var afterRestart: Bool {
        if case .interrupted(let reason) = task.state { reason == RunStore.restartReason } else { false }
    }

    var body: some View {
        let options = recoveryChoices
        InspectorPane(title: task.title, subtitle: "\(task.id) · lần chạy \(task.attempt) · \(TaskStatus(task.state).title.lowercased())") {
            Text(explanation).fixedSize(horizontal: false, vertical: true)
            ScopeGrid(scope: task.scope)
            if afterRestart {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Text("Bắt đầu").bold()
                    if task.draft == nil {
                        // Nothing to keep: say so instead of showing a locked choice.
                        Text("Từ đầu. Lượt trước chưa để lại bản nháp nào.")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                    } else {
                        Picker("Bắt đầu", selection: $start) {
                            startOption("Bản nháp đã giữ", "Tiếp tục từ đề xuất dang dở, không mất gì.").tag(RetryStart.draft)
                            startOption("Từ đầu", "Bỏ bản nháp và đọc lại ngữ cảnh.").tag(RetryStart.scratch)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                    }
                }
            }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text(afterRestart ? "Chạy lại \(task.id) với" : "Thử lại với").bold()
                Picker("Thử lại với", selection: $choice) {
                    ForEach(options.filter(\.isEnabled)) { option in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.title)
                            Text(option.detail).font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                        .tag(Optional(option.model))
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                ForEach(options.filter { $0.isEnabled == false }) { option in
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.title)
                            Text(option.detail).font(.callout)
                        }
                    } icon: {
                        Image(systemName: "lock")
                    }
                    .foregroundStyle(Palette.secondaryText)
                }
            }
            Text(model.store.desktop != nil ? "Core giữ các kết quả còn hợp lệ và kiểm tra lại đầu vào." : afterRestart
                 ? "Mở lại run không bao giờ tạo run thứ hai. Lần chạy \(task.attempt + 1) của \(task.id) chỉ bắt đầu khi bạn bấm."
                 : "Các tác vụ khác không bị ảnh hưởng. Lần chạy mới được ghi vào nhật ký.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
        } actions: {
            Button(model.store.desktop == nil ? "Hủy \(task.id)" : "Hủy run") {
                Task {
                    if model.store.desktop != nil { await model.controlRun(.cancel) }
                    else { await model.cancel(taskID: task.id) }
                }
            }
                .disabled(!model.canSendCommands || (model.store.desktop != nil && model.store.desktop?.gate?.taskId != task.id))
            Button(afterRestart ? "Chạy lại \(task.id)" : "Thử lại") {
                guard let choice else { return }
                let from = task.draft == nil ? RetryStart.scratch : start
                Task { await model.retry(taskID: task.id, model: choice, from: from) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(choice == nil || model.canSendCommands == false)
        }
        .onChange(of: [task.id] + options.map(\.model), initial: true) {
            choice = afterRestart && model.store.desktop == nil ? task.model : options.first(where: \.isEnabled)?.model
            start = task.draft == nil ? .scratch : .draft
        }
    }

    private func startOption(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(detail).font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    private var recoveryChoices: [ModelChoice] {
        guard let desktop = model.store.desktop else { return ModelChoice.options(for: task) }
        if ["failed", "interrupted"].contains(desktop.status) {
            return [ModelChoice(model: "retry-run", title: "Chạy lại từ run này", detail: "Core kiểm tra checkpoint và yêu cầu duyệt lại kế hoạch.", isEnabled: true)]
        }
        guard let gate = desktop.gate, gate.kind == "recovery", gate.taskId == task.id else { return [] }
        return (gate.options ?? []).map { ModelChoice(model: $0, title: $0, detail: "Worker CLI được phép", isEnabled: true) }
    }

    private var explanation: String {
        if let desktop = model.store.desktop { return desktop.problem ?? desktop.gate?.reason ?? desktop.status }
        let base = "\(task.runtime.displayName) đã cài và đã xác thực, nhưng model \(task.model) không trả lời."
        let draft = task.draft == nil ? " Chưa có đề xuất nào." : " Bản nháp được giữ lại."
        if case .interrupted(let reason) = task.state, reason == RunStore.restartReason {
            return "Lượt của \(task.id) bị cắt khi Core khởi động lại." + draft
        }
        return base + draft
    }
}
