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

    /// A refusal of the reviewed policy: byte limit, worker tools or task workspace. Never retried by itself.
    private var refusal: String? {
        guard model.desktop?.endedOnPolicyRefusal == true else { return nil }
        return model.desktop?.runErrorCode
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Mức dùng của các CLI").bold()
            if let code = refusal, let text = ExecutionText.failure(code) {
                if explainsLimit {
                    Label(text, systemImage: Self.symbol(code))
                        .font(.callout).foregroundStyle(Tone.attention.text)
                }
                if offersNewRun {
                    Button(WorkerText.limitRefusals.contains(code) ? "Run mới với giới hạn khác…" : "Run mới với lịch khác…") {
                        model.requestRepeatedRun()
                    }
                }
            }
            if let report {
                budget(report)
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
                    .help("Core từ chối gửi vì vượt giới hạn đầu vào worker hoặc hết lượt gọi của run. Không tính vào lượt gọi.")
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
            compactions(report.attempts.filter { $0.compaction != nil })
            receipts(model.desktop?.artifactReceipts ?? [])
            Text("Ước tính bằng số byte UTF-8 chia 4, làm tròn lên mỗi lượt gọi. Không phải số token tính phí, không cho biết hạn mức còn lại. Lượt bị ngắt trước khi ghi, route bị bỏ qua và checkpoint dùng lại không có số liệu.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    static func symbol(_ code: String) -> String {
        switch code {
        case "worker_context_limit": "ruler"
        case "run_call_limit", "auto_retry_limit": "number.circle"
        default: "hand.raised"
        }
    }

    /// Core's own reservation counters beside the reviewed limits. Never derived from calls or events.
    @ViewBuilder
    private func budget(_ report: CoreIPC.ExecutionReport) -> some View {
        let limits = report.executionPolicy?.runBudget ?? model.desktop?.executionPolicy?.runBudget
        if report.runBudget != nil || report.runBudgetMalformed || limits != nil {
            Text(RunBudgetText.title).font(.callout).bold().padding(.top, Metrics.xs)
            ForEach(Self.budgetRows(report, limits: limits), id: \.0) { row in
                LabeledContent(row.0, value: row.1).font(.callout).monospacedDigit()
            }
            Text("Số đã giữ chỗ do Core ghi, gồm cả lượt đang chạy hoặc bị ngắt, nên có thể lớn hơn số lượt đã xong. Còn 0 là hợp lệ.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    static func budgetRows(_ report: CoreIPC.ExecutionReport, limits: CoreIPC.RunBudget?) -> [(String, String)] {
        guard let used = report.runBudget else {
            let why = report.runBudgetMalformed ? "Core gửi số liệu không đọc được; chưa biết" : "chưa biết"
            return [(RunBudgetText.callsLabel, limits.map { "giới hạn \($0.maxCalls) · \(why)" } ?? why),
                    (RunBudgetText.retriesLabel, limits.map { "giới hạn \($0.maxAutoRetries) · \(why)" } ?? why)]
        }
        let calls = limits.map { " / \($0.maxCalls)" } ?? ""
        let retries = limits.map { " / \($0.maxAutoRetries)" } ?? ""
        return [(RunBudgetText.callsLabel, "đã giữ \(used.callsReserved)\(calls) · còn \(used.remainingCalls)"),
                (RunBudgetText.retriesLabel, "đã dùng \(used.autoRetriesReserved)\(retries) · còn \(used.remainingAutoRetries)")]
    }

    /// W6: which calls Core shortened. The totals above already reflect it, so nothing is added here.
    @ViewBuilder
    private func compactions(_ attempts: [CoreIPC.UsageAttempt]) -> some View {
        if !attempts.isEmpty {
            Text("Ngữ cảnh đã rút gọn").font(.callout).bold().padding(.top, Metrics.xs)
            ForEach(attempts) { attempt in
                if let compaction = attempt.compaction {
                    LabeledContent([attempt.taskId, attempt.agent].compactMap(\.self).joined(separator: " · "),
                                   value: WorkerText.compaction(compaction))
                        .font(.callout)
                }
            }
            Text("Số byte vào ở trên đã là sau khi rút gọn; phần bỏ đi không cộng thêm lần nữa.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    /// W7: receipts only. The stored bodies stay in Core and are never read here.
    @ViewBuilder
    private func receipts(_ rows: [ArtifactReceiptRow]) -> some View {
        if !rows.isEmpty {
            Text("Artifact riêng").font(.callout).bold().padding(.top, Metrics.xs)
            ForEach(rows) { row in
                LabeledContent(row.taskID.map { "\($0) · \(row.agent)" } ?? "\(row.agent) · đề xuất", value: WorkerText.receipt(row.receipt))
                    .font(.callout)
                    .textSelection(.enabled)
            }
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
