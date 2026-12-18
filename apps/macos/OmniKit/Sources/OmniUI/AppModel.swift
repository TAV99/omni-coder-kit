import Foundation
import Observation
import OmniCore

/// One window's view of Core: the folded event store plus every command as an intent.
@Observable
@MainActor
public final class AppModel {
    public private(set) var store = RunStore()
    /// The last command Core refused, in words for the person.
    public private(set) var commandError: String?
    /// Set by an inspector that offers a fresh run; the window opens its new-run sheet.
    public var newRunRequested = false
    /// What the requested New Run sheet starts from. Nil opens an empty sheet.
    public var newRunSeed: RunDraft?

    /// Open New Run prefilled from the displayed run, to change what stopped it. It has no parent and
    /// needs a fresh plan decision; nothing in it rises or is granted on its own.
    public func requestRepeatedRun() {
        newRunSeed = desktop.map(RunDraft.init(repeating:))
        newRunRequested = true
    }
    @ObservationIgnored private let core: any OmniCore
    /// The single consumer of `core.events`. An AsyncStream splits elements between
    /// consumers, so two windows each listening would each miss events.
    @ObservationIgnored private var listener: Task<Void, Never>?

    public init(core: any OmniCore) {
        self.core = core
    }

    /// Starts folding Core's events once; later calls do nothing. Safe from every window.
    public func startListening() {
        guard listener == nil else { return }
        let events = core.events
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.store.apply(event)
            }
        }
    }

    /// Folds Core's events until the stream ends. Prefer `startListening()` from views.
    public func listen() async {
        for await event in core.events {
            store.apply(event)
        }
    }

    // MARK: Derived

    public var run: Run? { store.runs.values.first }

    /// The Rust projection. Nil in previews, which never show Core-only controls.
    public var desktop: DesktopState? { store.desktop }

    var rust: RustSession? { core as? RustSession }

    /// Forget the displayed run, e.g. after opening another project.
    func reset() {
        store = RunStore()
        commandError = nil
    }

    /// Tasks in the run's order.
    public var tasks: [SquadTask] {
        (run?.taskIDs ?? []).compactMap { store.tasks[$0] }
    }

    public var needsYou: [SquadTask] { tasks.filter(\.state.needsYou) }

    public var canSendCommands: Bool { store.connection.acceptsCommands }

    /// The one attention row to show: the latest one that still applies.
    public var currentAttention: Attention? {
        store.attentions.last { attention in
            if let taskID = attention.taskID {
                return store.tasks[taskID]?.state.needsYou == true
            }
            return run.map { $0.stage.isHumanStop && $0.stage.rawValue == attention.id } ?? false
        }
    }

    /// The latest log lines from one role, oldest first.
    public func recentLog(role: String, limit: Int = 3) -> [LogEntry] {
        Array(store.log.filter { $0.actor == .role(name: role) }.suffix(limit))
    }

    public func dismissError() {
        commandError = nil
    }

    /// Drives the error alert; setting it to false dismisses the error.
    public var showsCommandError: Bool {
        get { commandError != nil }
        set { if newValue == false { commandError = nil } }
    }

    // MARK: Intents

    public func openProject(at url: URL) async {
        await perform { try await $0.openProject(at: url) }
    }

    public func createRun(goal: String, presetID: String, mode: RunMode) async {
        await perform { _ = try await $0.createRun(goal: goal, presetID: presetID, mode: mode) }
    }

    public func approvePlan() async {
        guard let runID = run?.id else { return }
        if let rust = core as? RustSession, let version = store.desktop?.gate?.version {
            await perform { _ in try await rust.submitPlan(runID: runID, version: version) }
        } else { await perform { try await $0.approvePlan(runID: runID) } }
    }

    public func requestPlanChange(note: String) async {
        guard let runID = run?.id else { return }
        if let rust = core as? RustSession, let version = store.desktop?.gate?.version {
            await perform { _ in try await rust.submitPlan(runID: runID, version: version, note: note) }
        } else { await perform { try await $0.requestPlanChange(runID: runID, note: note) } }
    }

    /// Approval is bound to the version the person is looking at. A newer version is refused.
    public func approvePlan(version: Int) async {
        guard let rust, let runID = run?.id else { return }
        await perform { _ in try await rust.submitPlan(runID: runID, version: version) }
    }

    public func requestPlanChange(version: Int, note: String) async {
        guard let rust, let runID = run?.id else { return }
        await perform { _ in try await rust.submitPlan(runID: runID, version: version, note: note) }
    }

    public func recover(version: Int, taskID: String, worker: String) async {
        guard let rust, let runID = run?.id else { return }
        await perform { _ in try await rust.recover(runID: runID, version: version, taskID: taskID, worker: worker) }
    }

    public func controlTurn(_ turn: CoreIPC.Turn, action: RustCoreClient.TurnAction) async {
        guard let rust, let runID = run?.id else { return }
        await perform { _ in try await rust.controlTurn(runID: runID, taskID: turn.taskId, turnID: turn.turnId, action: action) }
    }

    /// Validates locally first, so an invalid selection never leaves the window.
    public func correct(version: Int, taskID: String, findingIDs: [String], note: String) async {
        guard let rust, let runID = run?.id else { return }
        let allowed = Set(store.desktop?.correctableFindings(for: taskID).map(\.id) ?? [])
        guard !findingIDs.isEmpty, findingIDs.allSatisfy(allowed.contains) else {
            commandError = "Chỉ chọn mục review của tác vụ \(taskID)."
            return
        }
        await perform { _ in try await rust.correct(runID: runID, version: version, taskID: taskID, findingIDs: findingIDs, note: note) }
    }

    public func decideCandidate(digest: String, accept: Bool) async {
        guard let rust, let runID = run?.id else { return }
        await perform { _ in try await rust.decideCandidate(runID: runID, digest: digest, accept: accept) }
    }

    public func handoffPreview() async -> String? {
        guard let rust, let runID = run?.id else { return nil }
        do { return try await rust.handoffPreview(runID: runID) }
        catch { commandError = Self.message(for: error); return nil }
    }

    public func controlRun(_ action: RustCoreClient.Control) async {
        guard let rust = core as? RustSession, let runID = run?.id else { return }
        await perform { _ in try await rust.controlRun(runID: runID, action: action) }
    }

    public func retry(taskID: String, model: String, from start: RetryStart) async {
        await perform { try await $0.retryTask(taskID: taskID, model: model, from: start) }
    }

    public func cancel(taskID: String) async {
        await perform { try await $0.cancelTask(taskID: taskID) }
    }

    public func stopTurn(taskID: String) async {
        await perform { try await $0.stopTurn(taskID: taskID) }
    }

    public func sendCorrection(taskID: String, findingIDs: [String], note: String) async {
        await perform { try await $0.sendCorrection(taskID: taskID, findingIDs: findingIDs, note: note) }
    }

    public func accept(taskID: String) async {
        await perform { try await $0.acceptProposal(taskID: taskID) }
    }

    public func reject(taskID: String) async {
        await perform { try await $0.rejectProposal(taskID: taskID) }
    }

    /// Reads Core's Git status again. Core inspects the checkout; the app never runs Git.
    public func refreshGit() async {
        guard let rust = core as? RustSession else { return }
        do { try await rust.refreshGit() }
        catch { commandError = error.localizedDescription }
    }

    public func acceptedPatch() async -> String? {
        guard let rust = core as? RustSession, let runID = run?.id else { return nil }
        do { return try await rust.acceptedPatch(runID: runID) }
        catch { commandError = Self.message(for: error); return nil }
    }

    public func exportPatch(to url: URL) async {
        guard let runID = run?.id else { return }
        await perform { try await $0.exportPatch(runID: runID, to: url) }
    }

    // MARK: D/E/F reads. Results go to the caller only; nothing here is cached or logged.

    /// The run's usage report. Nil, with the reason in `commandError`, when Core cannot answer.
    public func executionReport() async -> CoreIPC.ExecutionReport? {
        guard let rust, let runID = run?.id else { return nil }
        do { return try await rust.executionReport(runID: runID) }
        catch { commandError = Self.readMessage(for: error); return nil }
    }

    /// Per-attempt file statistics of one run. No source text. Nil once another run is displayed.
    public func taskWorkspaces(runID: Int64) async -> CoreIPC.TaskWorkspaces? {
        guard let rust, run?.id == String(runID) else { return nil }
        guard let view = try? await rust.taskWorkspaces(runID: String(runID)), run?.id == String(runID) else { return nil }
        return view
    }

    public enum TaskDiffOutcome: Sendable {
        case diff(String)
        /// Core refused, e.g. the project's base changed since the task ran. Statistics still hold.
        case unavailable(String)
    }

    /// One file of a task proposal, after the person selected it. The text is returned, never kept here.
    public func taskDiff(runID: Int64, seq: Int64, path: String) async -> TaskDiffOutcome {
        let shown = "Run #\(runID) không còn đang mở. Mở lại run đó để xem diff."
        guard let rust else { return .unavailable("Chưa kết nối với Core.") }
        guard run?.id == String(runID) else { return .unavailable(shown) }
        do {
            let text = try await rust.taskDiff(runID: String(runID), seq: seq, path: path).diff
            return run?.id == String(runID) ? .diff(text) : .unavailable(shown)
        }
        catch IPCError.remote(_, let message) where message.contains("Task base changed") {
            return .unavailable("Tệp trong dự án đã đổi sau khi tác vụ chạy, nên diff riêng của tác vụ không còn dựng được. Số dòng thêm, bớt vẫn đúng với lúc tác vụ hoàn tất.")
        } catch IPCError.remote(_, let message) where message.contains("Project moved") {
            return .unavailable("Thư mục dự án đã bị di chuyển. Core không dựng diff cho đường dẫn mới.")
        } catch {
            return .unavailable(Self.readMessage(for: error))
        }
    }

    static func readMessage(for error: any Error) -> String {
        switch error as? IPCError {
        case .unsupported: "Core này chưa hỗ trợ thông tin này."
        case .remote(_, let message): "Core không trả được thông tin: \(message)"
        case .invalidResponse: "Core trả về dữ liệu không hợp lệ. App không hiển thị."
        default: message(for: error)
        }
    }

    /// The P7 thread for the displayed run, when Core offers one.
    public var conversation: ChatThread? { store.desktop?.conversation }

    /// Expanded subagent cards, by run and card ID. Kept across refreshes and tab switches.
    public var expandedCards: Set<String> = []

    /// Unsent clarification answers, by run, question ID and version. Survive tab and run switches.
    public var questionDrafts: [String: QuestionDraft] = [:]

    /// Lead P4: unsent worker question answers keyed strictly by `(run, task_id, turn_id, request_id)`
    /// so drafts never cross attempts or reassignments.
    public var workerQuestionDrafts: [String: QuestionDraft] = [:]

    public static func draftKey(run: Int64, group: CoreIPC.QuestionGroup) -> String {
        "\(run)/\(group.questionId)/\(group.version)"
    }

    public static func workerDraftKey(run: Int64, group: CoreIPC.WorkerQuestionGroup) -> String {
        "\(run)/\(group.taskId)/\(group.turnId)/\(group.requestId)"
    }

    /// Lead P4: submits validated answers bound to one live, unpaused worker question turn.
    @discardableResult
    public func answerWorkerQuestion(_ group: CoreIPC.WorkerQuestionGroup,
                                     answers: [CoreIPC.QuestionAnswer],
                                     explicitKey: String? = nil) async -> Bool {
        guard let rust = core as? RustSession, let runID = run?.id else { return false }
        do {
            _ = try await rust.answerWorkerQuestion(
                runID: runID, taskID: group.taskId, turnID: group.turnId,
                requestID: group.requestId, answers: answers, explicitKey: explicitKey
            )
            if let id = Int64(runID) { workerQuestionDrafts[Self.workerDraftKey(run: id, group: group)] = nil }
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    /// Lead P4: explicit receipt recovery for one saved uncertain `v1.worker_answer`.
    @discardableResult
    public func retryWorkerAnswer(storageKey: String) async -> Bool {
        guard let rust = core as? RustSession, let runID = run?.id else { return false }
        do {
            _ = try await rust.retryWorkerAnswer(runID: runID, storageKey: storageKey)
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    /// Lead P4: discards an uncertain worker answer without sending anything to Core.
    public func discardWorkerAnswer(storageKey: String) async {
        guard let rust = core as? RustSession, let runID = run?.id else { return }
        await rust.discardWorkerAnswer(runID: runID, storageKey: storageKey)
    }

    /// Submits one clarification group. The draft is kept until Core saves the answers.
    @discardableResult
    public func answerQuestions(_ group: CoreIPC.QuestionGroup, answers: [CoreIPC.QuestionAnswer]) async -> Bool {
        guard let rust = core as? RustSession, let runID = run?.id else { return false }
        do {
            try await rust.answerQuestions(runID: runID, questionID: group.questionId, version: group.version, answers: answers)
            if let id = Int64(runID) { questionDrafts[Self.draftKey(run: id, group: group)] = nil }
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    /// P10: asks the Lead to propose a new instruction. Returns whether Core took the request.
    @discardableResult
    public func steer(taskID: String, text: String) async -> Bool {
        guard let rust = core as? RustSession, let runID = run?.id else { return false }
        do {
            try await rust.steer(runID: runID, taskID: taskID, text: text)
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    /// P11: zero turns waiting off. The shown policy is always read back from Core.
    public func setQuotaPolicy(maxWaitSeconds: Int) async {
        guard let rust = core as? RustSession, let runID = run?.id else { return }
        do {
            try await rust.setQuotaPolicy(runID: runID, maxWaitSeconds: maxWaitSeconds)
            commandError = nil
        } catch {
            commandError = Self.message(for: error)
        }
    }

    public func discardPendingQuota() async {
        await (core as? RustSession)?.discardPendingQuota()
    }

    public func discardPendingSteer() async {
        await (core as? RustSession)?.discardPendingSteer()
    }

    public func decideSteering(requestID: String, version: Int, accept: Bool) async {
        guard let rust = core as? RustSession, let runID = run?.id else { return }
        do {
            try await rust.decideSteering(runID: runID, requestID: requestID, version: version, accept: accept)
            commandError = nil
        } catch {
            commandError = Self.message(for: error)
        }
    }

    /// P12: one decision for the live tool gate. Never sent automatically.
    public func decideTool(_ request: CoreIPC.ToolSummary, decision: CoreIPC.ToolDecision) async {
        guard let rust = core as? RustSession, let runID = run?.id else { return }
        do {
            try await rust.decideTool(runID: runID, requestID: request.requestId, version: request.version, decision: decision)
            commandError = nil
        } catch {
            commandError = Self.message(for: error)
        }
    }

    /// Returns whether Core recorded the request. On failure the sheet keeps the text.
    @discardableResult
    public func proposeReplan(_ text: String) async -> Bool {
        guard let rust = core as? RustSession, let runID = run?.id else { return false }
        do {
            try await rust.proposeReplan(runID: runID, text: text)
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    public func decideReplan(requestID: String, version: Int, decision: CoreIPC.ReplanDecision) async {
        guard let rust = core as? RustSession, let runID = run?.id else { return }
        do {
            try await rust.decideReplan(runID: runID, requestID: requestID, version: version, decision: decision)
            commandError = nil
        } catch {
            commandError = Self.message(for: error)
        }
    }

    public func discardPendingReplan(proposal: Bool) async {
        await (core as? RustSession)?.discardPendingReplan(proposal: proposal)
    }

    public func discardPendingTool() async {
        await (core as? RustSession)?.discardPendingTool()
    }

    public func discardPendingAnswer() async {
        await (core as? RustSession)?.discardPendingAnswer()
    }

    /// Returns whether Core queued the question. On failure the caller keeps the text.
    @discardableResult
    public func sendChat(_ text: String) async -> Bool {
        guard let rust = core as? RustSession, let runID = run?.id else { return false }
        do {
            try await rust.sendChat(runID: runID, text: text)
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    public func loadOlderChat() async {
        guard let rust = core as? RustSession else { return }
        do { try await rust.loadOlderChat() } catch { commandError = Self.message(for: error) }
    }

    public func discardUnsentChat() async {
        await (core as? RustSession)?.discardUnsentChat()
    }

    public func sendLeadMessage(_ text: String) async {
        guard let runID = run?.id else { return }
        await perform { try await $0.sendLeadMessage(runID: runID, text: text) }
    }

    /// Returns whether Core took the change.
    @discardableResult
    public func updatePermissions(presetID: String, changes: [PermissionChange]) async -> Bool {
        await perform { try await $0.updatePermissions(presetID: presetID, changes: changes) }
    }

    @discardableResult
    func perform(_ command: (any OmniCore) async throws -> Void) async -> Bool {
        do {
            try await command(core)
            commandError = nil
            return true
        } catch {
            commandError = Self.message(for: error)
            return false
        }
    }

    static func message(for error: any Error) -> String {
        switch error as? CoreError {
        case .notConnected: "Chưa kết nối với Core. Lệnh chưa được gửi."
        case .invalidState(let detail): "Core không thực hiện lệnh này: \(detail)."
        case .unknownTask(let id): "Không tìm thấy tác vụ \(id)."
        case nil: "Lệnh lỗi: \(error.localizedDescription)"
        }
    }
}
