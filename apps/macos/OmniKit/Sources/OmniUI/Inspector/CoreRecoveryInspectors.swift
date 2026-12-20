import OmniCore
import SwiftUI

/// A failed, interrupted or cancelled run: the original failure and an explicit retry with a parent.
/// Works before planning too, when there are no tasks yet.
struct RunRetryInspector: View {
    let model: AppModel
    let workspace: WorkspaceModel?
    var task: SquadTask?
    @State private var shareHandoff = false
    @State private var handoff: String?
    @State private var confirmsShare = false
    @State private var confirmsRecover = false
    @State private var selectedWave: CoreIPC.RecoveryWave?

    /// The worker input limit stopped the run: the same input under the same limit would stop again.
    /// A refusal of the reviewed policy (byte limit, worker tools, isolation). Repeating it cannot help,
    /// so a new reviewed run is the primary action and the plain retry loses ⌘↩.
    private var limitHit: Bool { model.desktop?.endedOnPolicyRefusal == true }
    private var byteLimitHit: Bool { model.desktop?.runErrorCode == "worker_context_limit" }
    /// A reviewed limit (bytes or run budget) stopped the run: the way out is a new run with other limits.
    private var newLimitsHit: Bool { model.desktop?.runErrorCode.map(WorkerText.limitRefusals.contains) ?? false }
    private var budgetHit: Bool { newLimitsHit && !byteLimitHit }
    private var retryKeepsPolicy: Bool { model.desktop?.retryKeepsPolicy ?? true }

    /// A retry child gets fresh counters but the very limits that stopped this run.
    static func budgetRetryNote(_ budget: CoreIPC.RunBudget?) -> String {
        let limits = budget.map { " \($0.maxCalls) lượt gọi và \(RunBudgetText.retries($0.maxAutoRetries)) lần tự thử lại" } ?? ""
        return "Chạy lại tạo run con có bộ đếm mới nhưng giữ nguyên giới hạn\(limits). Lead lập lại kế hoạch và cũng dùng lượt gọi; checkpoint đã xong, còn khớp được dùng lại. Để đổi giới hạn, tạo run mới: bạn sửa lịch rồi duyệt kế hoạch mới."
    }

    var body: some View {
        let desktop = model.desktop
        InspectorPane(title: "Chạy lại run", subtitle: desktop.map { "#\($0.run.id) · \(RunStatus($0.status).title.lowercased())" }) {
            if let desktop {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Lỗi gốc").bold()
                    Text(desktop.problem ?? RunStatus(desktop.status).title).textSelection(.enabled)
                    if let failed = desktop.recovery.first(where: { $0.kind == .failed }) {
                        Text("\(failed.taskIDs.joined(separator: ", ")): \(failed.reason.map(FailureReason.title) ?? "lỗi")")
                            .font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                    if let graph = desktop.graph {
                        if !graph.exhausted.isEmpty {
                            Text("CLI hết hạn mức: \(graph.exhausted.map(\.displayName).joined(separator: ", "))").font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                        if let left = graph.retriesRemaining {
                            Text("Còn \(left) lần sửa đồ thị trong run này").font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                    }
                }
                if let task {
                    Text("Tác vụ đang chọn: \(task.id) · \(task.title)").font(.callout).foregroundStyle(Palette.secondaryText)
                }
                QuotaSection(model: model)
                // A stopped run is where a worker input limit is explained and a new reviewed run is offered.
                if model.desktop?.canReadExecutionReport == true, model.desktop?.facts.mode != .rehearse {
                    ExecutionUsageSection(model: model, explainsLimit: false, offersNewRun: !limitHit)
                }
                if let status = desktop.sessionRecovery {
                    if status.isAvailable, let waves = status.waves, !waves.isEmpty {
                        Picker("Điểm khôi phục", selection: $selectedWave) {
                            Text("Mới nhất").tag(CoreIPC.RecoveryWave?.none)
                            ForEach(waves, id: \.self) { point in
                                Text("Lần \(point.attempt) · Wave \(point.wave)").tag(Optional(point))
                            }
                        }.onChange(of: status.id) { selectedWave = nil }
                        if selectedWave != nil {
                            Text("Chỉ dùng lại kết quả đến hết wave đã chọn. Các tác vụ sau đó sẽ chạy lại.")
                                .font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                    }
                    SessionRecoverySection(status: status, problem: desktop.recoveryProblem,
                                           enabled: workspace != nil && model.canSendCommands,
                                           recover: { confirmsRecover = true },
                                           openChild: { id in Task { await workspace?.open(run: id) } })
                }
                if desktop.sessionRecovery?.state == "inputs_changed", !desktop.leadNotes.isEmpty {
                    VStack(alignment: .leading, spacing: Metrics.sm) {
                        Text("Run này dùng ghi chú \(desktop.leadNotes.map { "#\($0.id) v\($0.version)" }.joined(separator: ", ")). Chạy lại không mang ghi chú sang; tạo run mới và chọn lại ghi chú đã xem.")
                            .font(.callout).foregroundStyle(Palette.secondaryText)
                        Button("Run mới với ghi chú chọn lại…") { model.newRunRequested = true }
                    }
                }
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Toggle("Chia sẻ tóm tắt run trước cho Lead mới", isOn: $shareHandoff)
                        .toggleStyle(.checkbox)
                    if shareHandoff {
                        if let handoff {
                            Text(handoff.isEmpty ? "Run trước không để lại tóm tắt." : handoff)
                                .font(.callout).monospaced().textSelection(.enabled)
                                .padding(Metrics.sm)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: Metrics.rowRadius))
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                Text("Run mới có khóa mới và parent #\(desktop.run.id), cùng dự án, mục tiêu, chế độ và test\(desktop.executionPolicy == nil ? "" : ", cùng lịch thực thi bạn đã duyệt"). Chỉ checkpoint đã hoàn tất, còn khớp đầu vào mới được dùng lại. Không tiếp tục bản nháp dang dở. Lead lập lại kế hoạch và chờ bạn duyệt.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                Text("Chạy lại không bật lại tra cứu cục bộ, đổi cấu trúc đồ thị hay ghi chú cho Lead. Muốn dùng lại thì tạo run mới và chọn lại.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                if byteLimitHit {
                    Label("Chạy lại giữ nguyên giới hạn đầu vào\(desktop.executionPolicy?.maxWorkerBytes.map { " " + ExecutionText.exactBytes($0) } ?? "") với cùng mục tiêu và đội, nên worker nhiều khả năng lại bị chặn. Để đổi giới hạn, tạo run mới: bạn sửa lịch rồi duyệt kế hoạch mới.", systemImage: "ruler")
                        .font(.callout).foregroundStyle(Tone.attention.text)
                }
                if budgetHit {
                    Label(Self.budgetRetryNote(desktop.executionPolicy?.runBudget), systemImage: "number.circle")
                        .font(.callout).foregroundStyle(Tone.attention.text)
                }
                if limitHit, !newLimitsHit, let reason = desktop.runErrorCode.flatMap(ExecutionText.failure) {
                    Label("\(reason) Chạy lại giữ nguyên lịch đã duyệt nên nhiều khả năng bị từ chối lần nữa.", systemImage: "hand.raised")
                        .font(.callout).foregroundStyle(Tone.attention.text)
                }
                if !retryKeepsPolicy {
                    Label("Core đang kết nối không nhận lại lịch thực thi của run này, nên không thể chạy lại với lịch bạn đã duyệt. Run cũ được giữ nguyên.", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(Tone.attention.text)
                    ForEach(desktop.retryPolicyIssues, id: \.self) { issue in
                        Text(issue).font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                }
            }
        } actions: {
            // After a byte refusal the way out is a new reviewed run; ⌘↩ never repeats the refused input.
            if limitHit {
                Button(newLimitsHit ? "Run mới với giới hạn khác…" : "Run mới với lịch khác…") { model.requestRepeatedRun() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.desktop == nil)
            }
            Button(limitHit ? (newLimitsHit ? "Chạy lại với giới hạn cũ" : "Chạy lại với lịch cũ") : "Chạy lại run") {
                if shareHandoff { confirmsShare = true } else { Task { await workspace?.retryRun(shareHandoff: false) } }
            }
            .modifier(RetryButtonStyle(primary: !limitHit))
            .disabled(workspace == nil || !model.canSendCommands || (shareHandoff && handoff == nil) || !retryKeepsPolicy)
            .confirmationDialog("Chia sẻ tóm tắt này với Lead mới?", isPresented: $confirmsShare) {
                Button("Chia sẻ và chạy lại") { Task { await workspace?.retryRun(shareHandoff: true) } }
            } message: {
                Text("Lead mới đọc tóm tắt ở trên. Nó có thể chứa văn bản do CLI tạo ra.")
            }
        }
        .confirmationDialog("Khôi phục phiên này thành một run con?", isPresented: $confirmsRecover) {
            Button("Khôi phục") { Task { await workspace?.recoverSession(wave: selectedWave) } }
        } message: {
            Text("Core tạo một run con từ kế hoạch đã lưu, kiểm tra lại đầu vào rồi chạy lại build, test và review. Việc này có thể dùng hạn mức của các CLI đã đăng nhập. Bạn sẽ duyệt kế hoạch của run con từ đầu.")
        }
        .task(id: shareHandoff) {
            if shareHandoff, handoff == nil { handoff = await model.handoffPreview() ?? "" }
        }
    }
}

/// The main retry action carries ⌘↩. Demoted, it has neither, so a byte refusal is never repeated by habit.
private struct RetryButtonStyle: ViewModifier {
    let primary: Bool

    func body(content: Content) -> some View {
        if primary {
            content.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

/// A recovery gate: Core's reason and the workers it offers. No arbitrary model choice.
struct CoreRecoveryInspector: View {
    let model: AppModel
    let task: SquadTask
    let gate: CoreIPC.Gate
    @State private var worker: String?

    var body: some View {
        let graph = model.desktop?.graph
        let node = graph?.nodes.first { $0.id == task.id }
        InspectorPane(title: task.title, subtitle: "\(task.id) · cần bạn chọn cách khôi phục") {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Vì sao dừng").bold()
                Text(gate.reason.map(FailureReason.title) ?? "Core cần quyết định khôi phục.")
                if let node {
                    Text("Phụ trách \(node.owner) · đang chạy bởi \(node.executor)\(node.attempt.map { " · lần bắt đầu \($0)" } ?? "")")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if let graph, !graph.exhausted.isEmpty {
                    Text("CLI hết hạn mức: \(graph.exhausted.map(\.displayName).joined(separator: ", "))").font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if let left = graph?.retriesRemaining {
                    Text("Còn \(left) lần sửa đồ thị").font(.callout).foregroundStyle(Palette.secondaryText)
                }
            }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Chạy tiếp với").bold()
                if (gate.options ?? []).isEmpty {
                    Text("Không còn worker đủ điều kiện. Sửa preset rồi chạy lại run.").foregroundStyle(Tone.attention.text)
                }
                Picker("Chạy tiếp với", selection: $worker) {
                    ForEach(gate.options ?? [], id: \.self) { name in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name == gate.executor ? "Thử lại với \(name)" : "Giao cho \(name)")
                            Text(name == gate.executor ? "Worker hiện tại" : "Worker dự phòng được phép; giữ quyền tệp của \(node?.owner ?? "chủ tác vụ")")
                                .font(.callout).foregroundStyle(Palette.secondaryText)
                        }
                        .tag(Optional(name))
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            ScopeGrid(scope: task.scope)
            Text("Lượt mới bắt đầu từ đầu. Kết quả còn hợp lệ của tác vụ khác được giữ.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        } actions: {
            Button("Áp dụng lựa chọn") {
                guard let worker, let taskID = gate.taskId else { return }
                Task { await model.recover(version: gate.version, taskID: taskID, worker: worker) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(worker == nil || !model.canSendCommands)
        }
        .onChange(of: gate, initial: true) { worker = gate.options?.first }
    }
}

/// Turn controls for the displayed turn: hold, release, stop and cancel are separate actions.
struct TurnControls: View {
    let model: AppModel
    let turn: CoreIPC.Turn
    @State private var confirmsCancel = false

    var body: some View {
        if turn.paused {
            Button("Thả kết quả") { Task { await model.controlTurn(turn, action: .resume) } }
                .help("Cho phép công bố kết quả của lượt này.")
        } else {
            Button("Giữ kết quả") { Task { await model.controlTurn(turn, action: .pause) } }
                .help("CLI vẫn chạy và có thể dùng hạn mức; kết quả chỉ công bố khi bạn thả.")
        }
        Button("Dừng lượt") { Task { await model.controlTurn(turn, action: .stop) } }
            .help("Ngắt CLI của lượt này. Run Điều phối có thể đề nghị khôi phục.")
        Button("Hủy tác vụ", role: .destructive) { confirmsCancel = true }
            .confirmationDialog("Hủy tác vụ \(turn.taskId)?", isPresented: $confirmsCancel) {
                Button("Hủy tác vụ", role: .destructive) { Task { await model.controlTurn(turn, action: .cancel) } }
            } message: {
                Text("Tác vụ bắt buộc bị hủy thì ứng viên đầy đủ không thể hoàn tất.")
            }
    }
}

/// P6: the saved session of an interrupted run. Phase and gate are history; checkpoints are candidates.
struct SessionRecoverySection: View {
    let status: CoreIPC.RecoveryStatus
    let problem: String?
    let enabled: Bool
    let recover: () -> Void
    let openChild: (Int64) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Khôi phục phiên").bold()
            VStack(alignment: .leading, spacing: 2) {
                if let phase = status.phase { Text("Pha lúc Core dừng: \(Self.phase(phase))") }
                if let gate = status.pendingGate {
                    Text("Đang chờ lúc dừng: \(Self.gate(gate)). Chỉ để tham khảo, run con có quyết định riêng.")
                }
                Text(status.checkpointTasks.isEmpty
                     ? "Không có checkpoint nào để dùng lại."
                     : "Có thể dùng lại: \(status.checkpointTasks.joined(separator: ", ")). Core kiểm tra lại trước khi dùng.")
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
            .accessibilityElement(children: .combine)
            switch status.state {
            case "available":
                Text("Run con giữ \(Self.settings(status)), nhưng không mang theo duyệt, tin nhắn, lượt đang chạy, ứng viên hay thao tác Git của run này.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
                if let problem { Label(problem, systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text).font(.callout) }
                Button(problem == nil ? "Khôi phục phiên…" : "Khôi phục lần nữa…", action: recover)
                    .disabled(!enabled)
            case "recovered":
                if let child = status.recoveredId {
                    Button("Mở run con #\(child)") { openChild(child) }
                }
            default:
                Label(RustSession.recoveryReason(status.state), systemImage: "lock")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }

    static func settings(_ status: CoreIPC.RecoveryStatus) -> String {
        let kept = [status.interactive == true ? "chế độ tương tác" : nil,
                    status.manualRecovery == true ? "khôi phục thủ công" : nil].compactMap { $0 }
        return kept.isEmpty ? "cùng thiết lập" : kept.joined(separator: " và ")
    }

    static func phase(_ phase: String) -> String {
        switch phase {
        case "plan": "lập kế hoạch"
        case "cook": "thực hiện"
        case "check": "kiểm tra"
        case "review": "review"
        default: phase
        }
    }

    static func gate(_ gate: String) -> String {
        switch gate {
        case "plan": "duyệt kế hoạch"
        case "recovery": "chọn cách khôi phục tác vụ"
        case "correction": "quyết định sửa lỗi"
        case "clarification": "trả lời câu hỏi của Lead"
        case "tool": "cho phép hoặc từ chối một lần tra cứu của Lead"
        case "replan": "chấp nhận hoặc từ chối đề xuất đổi cấu trúc đồ thị"
        default: gate
        }
    }
}
