import OmniCore
import SwiftUI

/// E: worker input and output sizes from Core's private journal, read only when asked.
/// Kept apart from the Lead's context budget. Sizes are estimates, never billing or quota.
struct ExecutionUsageSection: View {
    let model: AppModel
    /// False where the run's failure is already explained above, so only the way out is kept.
    var explainsLimit = true
    /// False where the surrounding pane already offers the new run as its main action.
    var offersNewRun = true
    @State private var report: CoreIPC.ExecutionReport?
    @State private var loading = false

    private var limitHit: Bool { model.desktop?.runErrorCode == "worker_context_limit" }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Mức dùng của các CLI").bold()
            if limitHit, let text = ExecutionText.failure("worker_context_limit") {
                if explainsLimit {
                    Label(text, systemImage: "ruler").font(.callout).foregroundStyle(Tone.attention.text)
                }
                if offersNewRun {
                    Button("Run mới với giới hạn khác…") { model.requestRepeatedRun() }
                }
            }
            if let report {
                content(report)
            } else {
                Text("Core đếm byte vào và ra của từng lượt gọi CLI trong run này. Đọc không gọi nhà cung cấp nào.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            Button(report == nil ? "Đọc mức dùng" : "Đọc lại") {
                Task {
                    loading = true
                    let runID = model.run?.id
                    let fresh = await model.executionReport()
                    if model.run?.id == runID { report = fresh ?? report }
                    loading = false
                }
            }
            .disabled(loading || model.run == nil)
        }
        .accessibilityElement(children: .contain)
        .onChange(of: model.run?.id) { report = nil }
    }

    @ViewBuilder
    private func content(_ report: CoreIPC.ExecutionReport) -> some View {
        if !report.enabled {
            Text("Run này không có lịch thực thi nên Core không đo. Không có số liệu không có nghĩa là bằng 0.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        } else {
            let t = report.totals
            LabeledContent("Lượt gọi", value: "\(t.calls)" + (t.errors > 0 ? " · \(t.errors) lỗi" : ""))
            if t.blocked > 0 {
                LabeledContent("Bị chặn trước khi gửi", value: "\(t.blocked)")
                    .help("Core từ chối gửi vì vượt giới hạn đầu vào worker. Không tính vào lượt gọi.")
            }
            LabeledContent("Ước lượng vào", value: "≈ \(t.estimatedInputTokens) token · \(ExecutionText.bytes(t.inputBytes))")
            LabeledContent("Ước lượng ra", value: "≈ \(t.estimatedOutputTokens) token · \(ExecutionText.bytes(t.outputBytes))")
            if t.removedContextBytes > 0 {
                LabeledContent("Nguồn đã lược bớt", value: ExecutionText.bytes(t.removedContextBytes))
                    .help("Byte nguồn ngoài phạm vi tác vụ mà Core không gửi cho worker.")
            }
            if report.reusedTasks > 0 {
                LabeledContent("Tác vụ dùng lại checkpoint", value: "\(report.reusedTasks)")
            }
            breakdown("Theo vai trò", report.byRole.sorted { $0.key < $1.key }.map { (role($0.key), $0.value) })
            breakdown("Theo CLI", report.byProvider.sorted { $0.key < $1.key }.map { (ProviderName.cli($0.key), $0.value) })
            breakdown("Theo tác vụ", report.byTask.map { ($0.task, $0.totals) })
            Text("Ước tính bằng số byte UTF-8 chia 4, làm tròn lên mỗi lượt gọi. Không phải số token tính phí, không cho biết hạn mức còn lại. Lượt bị ngắt trước khi ghi, route bị bỏ qua và checkpoint dùng lại không có số liệu.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    @ViewBuilder
    private func breakdown(_ title: String, _ rows: [(String, CoreIPC.UsageTotals)]) -> some View {
        if !rows.isEmpty {
            Text(title).font(.callout).bold().padding(.top, Metrics.xs)
            ForEach(rows, id: \.0) { name, totals in
                LabeledContent(name, value: line(totals)).font(.callout)
            }
        }
    }

    private func line(_ t: CoreIPC.UsageTotals) -> String {
        var parts = ["\(t.calls) lượt", "≈ \(t.estimatedInputTokens) vào", "≈ \(t.estimatedOutputTokens) ra"]
        if t.blocked > 0 { parts.append("\(t.blocked) bị chặn") }
        return parts.joined(separator: " · ")
    }

    private func role(_ raw: String) -> String {
        switch raw {
        case "lead": "Lead"
        case "worker": "Worker"
        case "reviewer": "Reviewer"
        default: raw
        }
    }
}
