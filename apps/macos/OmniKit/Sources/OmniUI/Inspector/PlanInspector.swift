import OmniCore
import SwiftUI

/// "Trước khi giao việc": what approving will spend and who will check the work.
struct PlanInspector: View {
    let model: AppModel
    @State private var isAskingForChange = false
    @State private var note = ""

    private var hasReviewer: Bool { model.store.desktop?.reviewer != nil || model.tasks.contains { $0.role == "Reviewer" } }

    /// The version on screen. Approval and change requests are bound to it.
    private var version: Int? { model.desktop?.plan?.version }

    var body: some View {
        InspectorPane(title: "Trước khi giao việc", subtitle: version.map { "Kế hoạch v\($0)" }) {
            if let facts = model.desktop?.facts {
                fact("Chế độ", "\(facts.mode.title). \(facts.mode.detail)")
                fact("CLI sẽ dùng", Array(Set(facts.team.map(\.provider.displayName))).sorted().joined(separator: ", "))
            } else {
                fact("Loại run", model.run?.mode == .rehearsal
                     ? "Diễn tập cục bộ: agent giả lập, không gọi model nào và không tốn phí."
                     : "Run thật: các agent gọi model qua CLI đã cài.")
                fact("Tài khoản sẽ dùng", accounts)
            }
            fact("Lệnh gọi có thể tính phí", model.store.desktop != nil ? "Chỉ dùng CLI. Core có thể chuyển tác vụ sang worker được phép." : "Không có. API trả phí đang tắt. Nếu một model không khả dụng, run dừng việc đó và hỏi bạn.")
            fact("Hạn mức còn lại", "Không rõ. Các CLI không báo hạn mức cho Omni.")
            QuotaSection(model: model)
            if let policy = model.desktop?.plan?.executionPolicy ?? model.desktop?.executionPolicy {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Lịch thực thi").bold()
                    ExecutionPolicySummary(policy: policy)
                }
            }
            if let waves = model.desktop?.plan?.waves, !waves.isEmpty {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Các đợt dự kiến (\(waves.count))").bold()
                    ForEach(Array(waves.enumerated()), id: \.offset) { idx, wave in
                        let names = wave.map { "\($0.id) (\($0.worker))" }.joined(separator: ", ")
                        Text("Đợt \(idx + 1): \(names)")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            LocalToolsSection(model: model)
            ContextBudgetSection(budget: model.desktop?.contextBudget, selected: model.desktop?.leadNotes ?? [],
                                 newRun: { model.newRunRequested = true })
            if let reviewer = model.desktop?.plan?.reviewer ?? model.desktop?.reviewer {
                Label("Reviewer: \(reviewer)", systemImage: "checkmark.shield")
                    .foregroundStyle(Tone.evidence.text)
            } else if hasReviewer {
                Label("Có reviewer bắt buộc", systemImage: "checkmark.shield")
                    .foregroundStyle(Tone.evidence.text)
            } else {
                Label("Chưa có reviewer. Thêm reviewer trong Cài đặt › Đội trước khi duyệt.", systemImage: "xmark.shield")
                    .foregroundStyle(Tone.error.text)
            }
        } actions: {
            Button("Yêu cầu Lead sửa kế hoạch") { isAskingForChange = true }
                .popover(isPresented: $isAskingForChange, arrowEdge: .top) { changeRequest }
            if version != nil {
                Text("Yêu cầu sửa giữ nguyên quyền đã cấp; các worker vẫn chờ đến khi bạn duyệt bản mới. Tin nhắn cho Lead không thay cho duyệt.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            Button(version.map { "Duyệt v\($0) và giao việc" } ?? "Duyệt và giao việc") {
                Task {
                    if let version { await model.approvePlan(version: version) } else { await model.approvePlan() }
                }
            }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(hasReviewer == false || model.canSendCommands == false || !policyReviewable)
        }
    }

    /// A gate policy with settings this build cannot show must not be approved from here.
    private var policyReviewable: Bool {
        (model.desktop?.plan?.executionPolicy ?? model.desktop?.executionPolicy)?.isRepresentable ?? true
    }

    private var accounts: String {
        let plans: [Runtime: String] = [.codex: "gói ChatGPT", .claude: "gói Claude", .agy: "gói Google"]
        let runtimes = Runtime.allCases.filter { runtime in model.tasks.contains { $0.runtime == runtime } }
        return runtimes.map { "\($0.displayName) · \(plans[$0] ?? "")" }.joined(separator: "\n")
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(title).bold()
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var changeRequest: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Lead sẽ sửa gì?").bold()
            TextField("Ví dụ: tách phần UI thành hai việc", text: $note, axis: .vertical)
                .lineLimit(3...6)
                .frame(width: 280)
            HStack {
                Spacer()
                Button("Hủy", role: .cancel) { isAskingForChange = false }
                Button("Gửi cho Lead") {
                    let text = note
                    note = ""
                    isAskingForChange = false
                    let shown = version
                    Task {
                        if let shown { await model.requestPlanChange(version: shown, note: text) }
                        else { await model.requestPlanChange(note: text) }
                    }
                }
                .disabled(note.trimmingCharacters(in: .whitespaces).isEmpty || note.utf8.count > 2048)
            }
        }
        .padding()
    }
}
