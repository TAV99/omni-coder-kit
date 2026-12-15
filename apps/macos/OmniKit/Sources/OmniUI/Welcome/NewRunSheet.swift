import OmniCore
import SwiftUI

/// A new goal for the squad. Nothing is proposed until you approve the Lead's plan.
struct NewRunSheet: View {
    let model: AppModel
    let projectName: String
    let preset: Preset?
    @Environment(\.dismiss) private var dismiss
    @State private var goal = ""
    @State private var mode = RunMode.rehearsal

    var body: some View {
        Form {
            Section {
                // Its own leading-aligned field: a goal is a sentence or two, not a value.
                TextField("Mục tiêu", text: $goal, prompt: Text("Ví dụ: thêm xuất hóa đơn PDF cho đơn hàng đã thanh toán"), axis: .vertical)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .lineLimit(3...6)
            } header: {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Text("Run mới · \(projectName)").font(.title3).bold().foregroundStyle(.primary)
                    Text("Mục tiêu")
                }
            }
            Section {
                LabeledContent("Đội", value: preset?.name ?? "Chưa có preset")
                Picker("Loại run", selection: $mode) {
                    Text("Diễn tập cục bộ").tag(RunMode.rehearsal)
                    Text("Run thật").tag(RunMode.real)
                }
                .pickerStyle(.segmented)
            }
            Section("Chi phí theo role") {
                if mode == .rehearsal {
                    Text("Diễn tập không gọi model nào và không tốn phí.").foregroundStyle(Palette.secondaryText)
                } else {
                    ForEach(preset?.roles ?? [], id: \.role) { role in
                        LabeledContent(role.role, value: "\(role.runtime.displayName) · gói thuê bao · hạn mức không rõ")
                    }
                }
            }
            Section {
                Text("Bước tiếp theo: AI Lead lập kế hoạch. Không agent nào soạn đề xuất trước khi bạn duyệt kế hoạch.")
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Hủy") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Tạo run") {
                    let text = goal
                    dismiss()
                    Task { await model.createRun(goal: text, presetID: preset?.id ?? "", mode: mode) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || preset == nil || model.canSendCommands == false)
            }
        }
    }
}
