import OmniCore
import SwiftUI

/// The Lead's plan, waiting for approval: who does what, and where each may read and propose.
struct PlanView: View {
    let model: AppModel

    var body: some View {
        List {
            Section {
                RunHeader(model: model).runHeaderRow()
                if let run = model.run {
                    Text("AI Lead đề xuất kế hoạch v\(model.desktop?.plan?.version ?? run.planVersion). Chưa agent nào được giao việc cho đến khi bạn duyệt.")
                        .foregroundStyle(Palette.secondaryText)
                        .runHeaderRow()
                }
            }
            if let plan = model.desktop?.plan {
                corePlan(plan)
            } else {
                Section {
                    ForEach(model.tasks) { task in
                        VStack(alignment: .leading, spacing: Metrics.xs) {
                            Text(task.title).fontWeight(.medium)
                            Text("\(task.role) · \(ModelName.display(task.model)) · \(task.runtime.displayName)")
                                .font(.callout)
                                .foregroundStyle(Palette.secondaryText)
                            scopeLine("Đọc", task.scope.read)
                            scopeLine("Đề xuất cho", task.scope.propose)
                        }
                        .padding(.vertical, 3)
                    }
                } header: {
                    RunSectionHeader(title: "Kế hoạch của AI Lead", detail: String(model.tasks.count))
                }
            }
        }
        .listStyle(.inset)
    }

    @ViewBuilder
    private func corePlan(_ plan: PlanProposal) -> some View {
        if let previous = plan.previousVersion {
            Section {
                let changes = PlanChangeSummary.make(plan)
                if changes.isEmpty {
                    Text("Không đổi tác vụ nào so với v\(previous).").foregroundStyle(Palette.secondaryText)
                }
                ForEach(changes, id: \.id) { change in
                    Label("\(change.word) \(change.id)", systemImage: change.symbol)
                }
            } header: {
                RunSectionHeader(title: "Thay đổi so với v\(previous)")
            }
        }
        if let policy = plan.executionPolicy {
            Section {
                ExecutionPolicySummary(policy: policy)
                Text(plan.plannedWaves == nil
                     ? "Các đợt dưới đây tính từ phụ thuộc giữa tác vụ."
                     : "Các đợt dưới đây là lịch Core lập theo chính sách này. Sau khi duyệt, đồ thị hiện thứ tự thực tế, kể cả khi đổi worker hay đổi cấu trúc.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            } header: {
                RunSectionHeader(title: "Lịch thực thi đã duyệt khi tạo run")
            }
        }
        ForEach(Array(plan.waves.enumerated()), id: \.offset) { index, wave in
            Section {
                ForEach(wave, id: \.id) { task in
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        Text("\(Text(task.id).monospaced().foregroundStyle(Palette.secondaryText))  \(Text(task.task).fontWeight(.medium))")
                        Text("Phụ trách: \(task.worker)\(owner(task.worker).map { " · \($0.provider.displayName) · quyền \($0.permission.title)" } ?? "")")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                        scopeLine("Ghi", task.writes)
                        if !task.dependsOn.isEmpty { scopeLine("Sau", task.dependsOn) }
                    }
                    .padding(.vertical, 3)
                    .accessibilityElement(children: .combine)
                }
            } header: {
                RunSectionHeader(title: "Đợt \(index + 1)", detail: index == 0 ? "chạy trước" : "chờ đợt \(index)")
            }
        }
        Section {
            if let reviewer = plan.reviewer {
                Label("\(reviewer) review toàn bộ kết quả trước khi bạn quyết định", systemImage: "checkmark.shield")
                    .foregroundStyle(Tone.evidence.text)
            } else {
                Label("Đội không có reviewer", systemImage: "xmark.shield").foregroundStyle(Tone.error.text)
            }
        } header: {
            RunSectionHeader(title: "Reviewer")
        }
    }

    private func owner(_ name: String) -> CoreIPC.Agent? {
        model.desktop?.facts.team.first { $0.name == name }
    }

    private func scopeLine(_ label: String, _ globs: [String]) -> some View {
        Text("\(Text(label).foregroundStyle(Palette.secondaryText))  \(Text(globs.isEmpty ? "không" : globs.joined(separator: ", ")).monospaced())")
            .font(.callout)
            .textSelection(.enabled)
    }
}

/// Added, removed and changed tasks, in that order.
struct PlanChangeSummary {
    struct Change { let id, word, symbol: String }

    static func make(_ plan: PlanProposal) -> [Change] {
        plan.added.map { Change(id: $0, word: "Thêm", symbol: "plus.circle") }
            + plan.removed.map { Change(id: $0, word: "Bỏ", symbol: "minus.circle") }
            + plan.changed.map { Change(id: $0, word: "Sửa", symbol: "pencil.circle") }
    }
}

