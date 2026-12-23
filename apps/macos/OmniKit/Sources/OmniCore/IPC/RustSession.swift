import Foundation

/// One displayed run per desktop window. Only an explicit user action starts a new job.
public actor RustSession: OmniCore {
    public nonisolated let events: AsyncStream<CoreEvent>
    /// Reads that never start work: teams, history, probe. Mutations go through the session.
    public nonisolated let client: RustCoreClient
    private let sink: AsyncStream<CoreEvent>.Continuation
    private let preset: String
    private let mode: CoreIPC.Mode
    private let manualRecovery: Bool
    private let team: [CoreIPC.Agent]
    private var project: URL
    private var runID: Int64?
    private var snapshot: CoreIPC.Snapshot?
    private var manifest: CoreIPC.Manifest?
    private var evidence: CoreIPC.TestEvidence?
    private var files: [FileChange] = []
    private var candidateProblem: String?
    private var candidateCheckedAt = Date.distantPast
    /// Core's export state (P2). Re-read with the candidate.
    private var ship: CoreIPC.Ship?
    /// Local Git readiness (P3). Read again on reconnect and on request, not on every poll.
    private var git: CoreIPC.GitStatus?
    private var gitProblem: String?
    /// PR and release copy for `ship.digest` (P3).
    private var draft: CoreIPC.ShipDraft?
    /// GitHub draft receipts (P4). Local SQLite history read through Core.
    private var github: CoreIPC.GitHubStatus?
    /// Cached GitHub tracking (P5), read on the same triggers as the receipts.
    private var tracking: CoreIPC.GitHubTracking?
    /// The AI Lead thread (P7). Older pages and unresolved sends survive refreshes.
    private var thread: ChatThread?
    /// Private clarification history (P8), reread on the same triggers as the thread.
    private var questions: CoreIPC.QuestionHistory?
    /// Subagent cards (P9). Rebuilt from page one at each refresh; cleared on run change.
    private var agents: AgentDeck?
    /// Session recovery facts for an interrupted run (P6). Read-only history.
    private var recovery: CoreIPC.RecoveryStatus?
    /// Set when a recovery reply was lost; the saved key is reused on the next try.
    private var recoveryProblem: String?
    /// P10 transient Lead reply text for unanswered questions. Never history.
    private var previews: PreviewBook?
    /// A steering request whose receipt is unknown. Resent only by the person, with the same key and text.
    private var pendingSteer: PendingSteer?
    /// A steering decision whose receipt is unknown, bound to its request and version.
    private var decisionProblem: (requestID: String, version: Int, text: String)?
    /// The latest steering step Core recorded for this run.
    private var steerOutcome: SteerOutcome?
    /// P11 quota policy, observations and waits for the displayed run.
    private var quota: CoreIPC.QuotaView?
    /// A policy change whose receipt is unknown. Saved per Core home; resent only by the person.
    private var pendingQuota: PendingQuotaPolicy?
    /// An answer whose receipt is unknown. Bound to its run and never sent to another one.
    private var pendingAnswer: PendingAnswer?
    /// P12 adapters, passive declarations and request summaries for the displayed run.
    private var tools: CoreIPC.ToolsView?
    /// The private preview of the live tool gate only. Never logged or exported.
    private var toolPreview: CoreIPC.ToolRequest?
    /// Where each request opened in the run, from Core's timeline, to place it in the Lead thread.
    private var toolSeqs: [String: Int64] = [:]
    /// A tool decision whose receipt is unknown. Resent only by the person, with the same key and choice.
    private var pendingTool: PendingToolDecision?
    /// P13 structural requests of the displayed run, by request ID, as Core last reported them.
    private var replans: [String: CoreIPC.ReplanView] = [:]
    /// Where each structural request first appeared in the timeline, and who asked.
    private var replanSeqs: [String: Int64] = [:]
    private var replanAuthors: [String: String] = [:]
    /// Commands whose receipt is unknown, mirrored from the per-home key store.
    private var pendingProposal: PendingReplanCommand?
    private var pendingReplanDecision: PendingReplanCommand?
    /// P14: the latest Lead budget of the displayed run.
    private var budget: CoreIPC.ContextBudget?
    /// Lead P4: private worker dialogue history bounded by snapshot `throughSeq`.
    private var workerDialogue: [CoreIPC.WorkerDialogueItem] = []
    /// Lead P4: uncertain `v1.worker_answer` payloads keyed per `(taskID, turnID, requestID)`.
    private var pendingWorkerAnswers: [String: CoreIPC.WorkerAnswerOutstanding] = [:]
    /// The timeline cursor (P1). Separate from the event cursor.
    private var timelineAfter: Int64 = 0
    private var projection = Projection()
    private var sequence: UInt64 = 0
    private var busy = false
    private var watching = false
    /// Bumped whenever the displayed run changes. A refresh for an older run is discarded.
    private var generation = 0
    private var pending: CoreIPC.Job?

    public init(client: RustCoreClient, project: URL, preset: String, team: [CoreIPC.Agent],
                mode: CoreIPC.Mode = .live, runID: Int64? = nil, manualRecovery: Bool = false) throws {
        try CoreIPC.requireCLI(team)
        guard client.health.supports("v1.approve_plan"), client.health.supports("v1.decide_candidate")
        else { throw IPCError.unsupported("desktop") }
        (events, sink) = AsyncStream.makeStream()
        self.client = client
        self.project = project
        self.preset = preset
        self.team = team
        self.mode = mode
        self.runID = runID
        self.manualRecovery = manualRecovery
    }

    deinit { sink.finish() }

    public var projectURL: URL { project }
    public var displayedRunID: Int64? { runID }

    private func emit(_ payload: CoreEvent.Payload) {
        sequence += 1
        sink.yield(.init(seq: sequence, at: Date(), payload: payload))
    }

    public func watch() async {
        guard !watching else { return }
        watching = true
        defer { watching = false }
        var attempts = 0
        var last = Date()
        while !Task.isCancelled {
            do {
                try await refresh()
                if attempts > 0 {
                    emit(.connection(state: .connected))
                    // A ref can move without a Core event, so read Git again after an outage.
                    try? await refreshGit()
                }
                attempts = 0
                last = Date()
            } catch {
                attempts += 1
                emit(.connection(state: .reconnecting(attempt: attempts, snapshotAt: last)))
            }
            let delay = attempts > 0 || snapshot?.run.finished != nil ? 1500 : 300
            try? await Task.sleep(for: .milliseconds(delay))
        }
    }

    public func refresh() async throws {
        guard let id = runID, !busy else { return }
        busy = true
        defer { busy = false }
        let started = generation
        let fresh = try await client.snapshot(id)
        guard started == generation else { return }
        if let snapshot, snapshot.run.key != fresh.run.key { throw IPCError.invalidResponse }
        let cursor = CoreIPC.Cursor(runID: id, after: snapshot?.throughSeq ?? 0)
        if let old = snapshot, fresh.throughSeq == old.throughSeq, old.turns == fresh.turns,
           old.chatOpen == fresh.chatOpen, old.gate == fresh.gate,
           old.steeringTasks == fresh.steeringTasks, old.steeringBusy == fresh.steeringBusy,
           old.canProposeReplan == fresh.canProposeReplan,
           old.workerQuestions == fresh.workerQuestions {
            try await recheckCandidate(started)
            // Another window may have recovered this parent: that changes no parent event or cursor.
            let shownRecovery = recovery
            if fresh.run.status == "interrupted" {
                try await loadRecovery(fresh, generation: started)
                guard started == generation else { return }
            }
            let previews = try await loadPreviews(fresh, generation: started)
            if previews || recovery != shownRecovery, started == generation {
                emit(.desktop(state: render(), entries: []))
            }
            return
        }
        let delta = try await client.events(after: cursor, through: fresh)
        guard started == generation else { return }
        var next = projection
        var entries = try next.consume(delta, run: fresh.run)
        // Prefer Core's filtered timeline: it never carries raw messages.
        var timelineCursor = timelineAfter
        if client.health.supports("v1.timeline") {
            entries = []
            while timelineCursor < fresh.throughSeq {
                let page = try await client.timeline(fresh.run.id, after: timelineCursor, through: fresh.throughSeq)
                entries += page.items.map { $0.activity(in: fresh.run) }
                for item in page.items where item.kind.hasPrefix("replan_") {
                    guard let request = item.data["request_id"]?.string else { continue }
                    replanSeqs[request] = min(replanSeqs[request] ?? .max, item.seq)
                    if item.kind == "replan_requested" { replanAuthors[request] = item.agent }
                }
                for item in page.items where item.kind == "tool_requested" {
                    if let request = item.data["request_id"]?.string { toolSeqs[request] = item.seq }
                }
                for outcome in page.items.compactMap({ SteerOutcome(runID: fresh.run.id, item: $0) }) {
                    steerOutcome = steerOutcome.map { $0.followed(by: outcome) } ?? outcome
                }
                guard page.nextAfter > timelineCursor || !page.hasMore else { throw IPCError.invalidCursor }
                timelineCursor = page.nextAfter
                if !page.hasMore { break }
            }
        }
        try await loadCandidate(fresh, generation: started)
        guard started == generation else { return }
        try await loadGit(fresh, generation: started)
        guard started == generation else { return }
        try await loadConversation(fresh, generation: started)
        guard started == generation else { return }
        try await loadWorkerDialogue(fresh, generation: started)
        guard started == generation else { return }
        _ = try await loadPreviews(fresh, generation: started)
        guard started == generation else { return }
        // A decision Core no longer waits for is durable or expired: never resend it.
        if let problem = decisionProblem, fresh.gate?.requestId != problem.requestID || fresh.gate?.version != problem.version {
            decisionProblem = nil
        }
        snapshot = fresh
        projection = next
        timelineAfter = timelineCursor
        emit(.desktop(state: render(), entries: entries))
    }

    private func render() -> DesktopState {
        var state = projection.render(snapshot!, manifest: manifest, files: files, evidence: evidence, problem: candidateProblem)
        state.roles = snapshot?.roles
        state.skillManifest = snapshot?.skillManifest
        state.ship = ship
        state.git = git
        state.gitProblem = gitProblem
        state.github = github
        state.tracking = tracking
        state.conversation = thread
        state.questions = questions
        state.agents = agents
        state.sessionRecovery = recovery
        state.recoveryProblem = recoveryProblem
        state.quota = quota.flatMap { $0.id == snapshot?.run.id ? $0 : nil }
        state.pendingQuota = pendingQuota.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.canSetQuotaPolicy = client.health.supports("v1.set_quota_policy")
        state.steeringTasks = snapshot?.steeringTasks ?? []
        state.steeringBusy = snapshot?.steeringBusy ?? false
        state.previews = previews.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.pendingSteer = pendingSteer.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.steerOutcome = steerOutcome.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.steeringDecisionProblem = decisionProblem.flatMap {
            snapshot?.gate?.requestId == $0.requestID && snapshot?.gate?.version == $0.version ? $0.text : nil
        }
        state.pendingAnswer = pendingAnswer.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.tools = tools.flatMap { $0.id == snapshot?.run.id ? $0 : nil }
        state.toolPreview = toolPreview.flatMap { preview in
            let gate = snapshot?.gate
            return preview.id == snapshot?.run.id && gate?.isTool == true && gate?.requestId == preview.requestId
                && gate?.version == preview.version ? preview : nil
        }
        state.toolSeqs = tools?.id == snapshot?.run.id ? toolSeqs : [:]
        state.pendingTool = pendingTool.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.canUseLocalTools = client.supportsLocalTools
        let mine = replans.values.filter { $0.id == snapshot?.run.id }
        state.replans = mine.sorted { (replanSeqs[$0.requestId] ?? .max, $0.requestId) < (replanSeqs[$1.requestId] ?? .max, $1.requestId) }
        state.replanSeqs = replanSeqs
        state.replanAuthors = replanAuthors
        state.pendingReplanProposal = pendingProposal.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.pendingReplanDecision = pendingReplanDecision.flatMap { $0.runID == snapshot?.run.id ? $0 : nil }
        state.canUseStructuralReplans = client.supportsStructuralReplans
        state.structuralReplans = snapshot?.run.structuralReplans == true
        state.contextBudget = budget.flatMap { $0.id == snapshot?.run.id ? $0 : nil }
        state.leadNotes = snapshot?.run.leadNotes ?? []
        state.canUseMemory = client.supportsMemory
        state.executionPolicy = snapshot?.run.executionPolicy
        state.runErrorCode = snapshot?.run.errorCode
        state.canReadExecutionReport = client.supportsExecutionPolicy
        state.canReadTaskWorkspaces = client.supportsTaskWorktrees && snapshot?.run.executionPolicy?.usesWorktrees == true
        state.canAssignFindings = client.health.canAssignFindings
        state.retryPolicyIssues = snapshot.flatMap { s in s.run.executionPolicy.map { client.workerSupport.issues($0, team: s.run.team) } } ?? []
        state.artifactReceipts = projection.receipts
        state.workerQuestions = snapshot?.workerQuestions ?? []
        state.workerDialogue = workerDialogue
        state.pendingWorkerAnswers = pendingWorkerAnswers.filter { $0.value.runID == snapshot?.run.id }
        state.canUseWorkerQuestions = client.supportsWorkerQuestions
        state.workerQuestionsEnabled = snapshot?.run.workerQuestions == true || !(snapshot?.workerQuestions ?? []).isEmpty || !workerDialogue.isEmpty
        state.canProposeReplan = client.supportsStructuralReplans && snapshot?.canProposeReplan == true
            && snapshot?.run.status == "running" && state.pendingReplanProposal == nil
        state.draft = draft.flatMap { $0.digest == ship?.digest && ship?.state == "ready" ? $0 : nil }
        return state
    }

    /// Core's own export state. A remote error means Core cannot tell; transport errors propagate.
    private func loadShip(_ fresh: CoreIPC.Snapshot) async throws {
        guard client.health.supports("v1.ship"), fresh.run.test != nil, !fresh.run.rehearsal,
              !RunFacts.active(fresh.run.status) else { ship = nil; return }
        do { ship = try await client.ship(fresh.run.id) }
        catch IPCError.remote { ship = nil }
    }

    /// Git status and draft text. Late answers for another run or another digest are dropped.
    private func loadGit(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        // Receipts are independent of Ship and Git state: a run keeps them after any change.
        if client.health.supports("v1.github_status"), !fresh.run.rehearsal {
            do {
                let receipts = try await client.githubStatus(fresh.run.id)
                guard started == generation else { return }
                github = receipts
            } catch IPCError.remote {
                guard started == generation else { return }
                github = nil
            }
        } else {
            github = nil
        }
        if client.health.supports("v1.github_tracking"), !fresh.run.rehearsal {
            do {
                let observed = try await client.githubTracking(fresh.run.id)
                guard started == generation else { return }
                tracking = observed
            } catch IPCError.remote {
                guard started == generation else { return }
                tracking = nil
            }
        } else {
            tracking = nil
        }
        guard fresh.run.test != nil, !fresh.run.rehearsal, !RunFacts.active(fresh.run.status) else {
            (git, gitProblem, draft) = (nil, nil, nil)
            return
        }
        if client.health.supports("v1.git_status") {
            do {
                let status = try await client.gitStatus(fresh.run.id)
                guard started == generation else { return }
                (git, gitProblem) = (status, nil)
            } catch IPCError.remote(_, let message) {
                guard started == generation else { return }
                (git, gitProblem) = (nil, message)
            }
        } else {
            (git, gitProblem) = (nil, nil)
        }
        guard client.health.supports("v1.ship_draft"), let ship, ship.state == "ready", let digest = ship.digest else {
            draft = nil
            return
        }
        guard draft?.digest != digest else { return }
        do {
            let text = try await client.shipDraft(fresh.run.id, digest: digest)
            guard started == generation, self.ship?.digest == digest else { return }
            draft = text
        } catch IPCError.remote {
            guard started == generation else { return }
            draft = nil
        }
    }

    /// Reads the checkout again, even when Core has no new events. Never runs Git itself.
    public func refreshGit() async throws {
        guard let snapshot else { return }
        let started = generation
        try await loadShip(snapshot)
        guard started == generation else { return }
        try await loadGit(snapshot, generation: started)
        guard started == generation else { return }
        try await loadConversation(snapshot, generation: started)
        guard started == generation else { return }
        emit(.desktop(state: render(), entries: []))
    }

    /// The newest page, plus any unresolved rows it no longer covers. Late pages are dropped.
    private func loadConversation(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        try await loadRecovery(fresh, generation: started)
        guard started == generation else { return }
        try await loadQuota(fresh, generation: started)
        guard started == generation else { return }
        try await loadAgents(fresh, generation: started)
        guard started == generation else { return }
        try await loadQuestions(fresh, generation: started)
        guard started == generation else { return }
        try await loadTools(fresh, generation: started)
        guard started == generation else { return }
        try await loadReplans(fresh, generation: started)
        guard started == generation else { return }
        await loadBudget(fresh, generation: started)
        guard started == generation else { return }
        guard client.health.supports("v1.conversation"), fresh.run.interactive == true else {
            thread = nil
            return
        }
        let page: CoreIPC.Conversation
        do { page = try await client.conversation(fresh.run.id) }
        catch IPCError.remote {
            guard started == generation else { return }
            if thread?.runID != fresh.run.id { thread = nil }
            return
        }
        guard started == generation, page.id == fresh.run.id else { return }
        if thread?.runID == page.id { thread?.mergeLatest(page) } else { thread = ChatThread(page: page) }
        for id in thread?.unresolved(outside: page) ?? [] {
            let row = try await client.conversation(page.id, before: id + 1, limit: 1)
            guard started == generation, thread?.runID == row.id else { return }
            thread?.merge(row.items.filter { $0.messageId == id })
        }
    }

    /// Polls previews for unanswered questions while the run is live. Returns whether anything changed.
    /// Stops on an answer, cancellation or run change; a saved answer always wins over a preview.
    private func loadPreviews(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws -> Bool {
        let old = previews
        guard client.health.supports("v1.reply_preview"), fresh.run.status == "running",
              let open = thread, open.runID == fresh.run.id else {
            previews = nil
            return old != nil
        }
        let waiting = open.items.filter { $0.unresolved && $0.answer == nil }.map(\.messageId)
        var book = previews?.runID == fresh.run.id ? previews! : PreviewBook(runID: fresh.run.id)
        book.keep(only: Set(waiting))
        for id in waiting {
            let read: CoreIPC.ReplyPreview
            do { read = try await client.replyPreview(fresh.run.id, messageID: id) }
            catch IPCError.remote { book.drop(id); continue }
            guard started == generation else { return false }
            book.apply(read)
        }
        previews = book.previews.isEmpty ? nil : book
        return previews != old
    }

    /// Asks the Lead to propose a new instruction for one unstarted task. Never applied without
    /// an explicit acceptance. A lost reply keeps the key and exact text for a manual resend.
    @discardableResult
    public func steer(runID: String, taskID: String, text: String) async throws -> CoreIPC.SteerReceipt {
        let s = try current(runID)
        guard client.health.supports("v1.steer") else { throw IPCError.unsupported("v1.steer") }
        guard PendingSteer.fits(text) else {
            throw CoreError.invalidState("Chỉ dẫn trống, có ký tự NUL hoặc dài quá \(PendingSteer.maxTextBytes) byte UTF-8")
        }
        let key: String
        if let pending = pendingSteer, pending.runID == s.run.id {
            guard pending.taskID == taskID, pending.text == text else {
                throw CoreError.invalidState("Còn một yêu cầu đổi chỉ dẫn chưa rõ đã tới Core chưa. Gửi lại đúng yêu cầu đó hoặc bỏ nó trước.")
            }
            key = pending.key
        } else {
            guard s.steeringTasks?.contains(taskID) == true, s.steeringBusy != true, s.gate == nil,
                  s.run.status == "running" else {
                throw CoreError.invalidState("Tác vụ này không còn đổi chỉ dẫn được: đã bắt đầu, đang có yêu cầu khác hoặc đang chờ bạn quyết định.")
            }
            key = "steer-\(s.run.id)-" + UUID().uuidString.lowercased()
            pendingSteer = PendingSteer(runID: s.run.id, taskID: taskID, text: text, key: key)
        }
        pendingSteer?.problem = nil
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.SteerReceipt
        do {
            receipt = try await client.steer(s.run.id, key: key, taskID: taskID, text: text)
        } catch IPCError.remote(let code, let message) {
            // Refused, so nothing is pending. Read the snapshot again before anything else.
            if pendingSteer?.key == key { pendingSteer = nil }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if pendingSteer?.key == key {
                pendingSteer?.problem = "Không rõ Core đã nhận yêu cầu chưa. Gửi lại dùng đúng nội dung và khoá cũ, không tạo yêu cầu thứ hai."
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
        if pendingSteer?.key == key { pendingSteer = nil }
        await reread(generation: started)
        return receipt
    }

    public func discardPendingSteer() {
        guard pendingSteer != nil else { return }
        pendingSteer = nil
        if snapshot != nil { emit(.desktop(state: render(), entries: [])) }
    }

    /// Accept or reject the open proposal. Bound to its request ID and version; a resend after a
    /// lost reply uses the same key, and a decision Core already saved is never sent again.
    @discardableResult
    public func decideSteering(runID: String, requestID: String, version: Int, accept: Bool) async throws -> CoreIPC.SteerReceipt {
        let s = try current(runID)
        guard client.health.supports("v1.decide_steering") else { throw IPCError.unsupported("v1.decide_steering") }
        guard let gate = s.gate, gate.isSteering, gate.requestId == requestID, gate.version == version else {
            throw CoreError.invalidState("Đề xuất này không còn chờ bạn quyết định.")
        }
        guard s.run.status == "running" else {
            throw CoreError.invalidState("Run đang tạm dừng hoặc đang dừng. Tiếp tục run rồi quyết định.")
        }
        let key = RustCoreClient.steeringDecisionKey(run: s.run.id, requestID: requestID, version: version, accept: accept)
        decisionProblem = nil
        let started = generation
        let receipt: CoreIPC.SteerReceipt
        do {
            receipt = try await client.decideSteering(s.run.id, key: key, requestID: requestID, version: version, accept: accept)
        } catch IPCError.remote(let code, let message) {
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if started == generation {
                decisionProblem = (requestID, version, "Không rõ Core đã lưu quyết định chưa. Bấm lại đúng lựa chọn đó: app gửi cùng khoá, Core không lưu hai lần.")
                emit(.desktop(state: render(), entries: []))
            }
            throw error
        }
        await reread(generation: started)
        return receipt
    }

    /// Quota facts for any run on a Core that offers them, reread on reconnect. History never starts a timer.
    private func loadQuota(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.health.supports("v1.quota") else { quota = nil; return }
        do {
            let view = try await client.quota(fresh.run.id)
            guard started == generation else { return }
            quota = view
            if pendingQuota?.runID != fresh.run.id { pendingQuota = client.quotaPolicyKeys.pending(for: fresh.run.id) }
        } catch IPCError.remote {
            guard started == generation else { return }
            quota = nil
        }
    }

    /// Sets this run's maximum quota wait; zero turns waiting off. Only after an explicit request.
    /// A lost reply keeps the saved key and value; Core replays its original receipt for them and
    /// never reapplies that older policy, so the current value is always read back from `v1.quota`.
    @discardableResult
    public func setQuotaPolicy(runID: String, maxWaitSeconds: Int) async throws -> CoreIPC.QuotaPolicyReceipt {
        let s = try current(runID)
        guard client.health.supports("v1.set_quota_policy"), client.health.supports("v1.quota") else {
            throw IPCError.unsupported("v1.set_quota_policy")
        }
        guard (0...CoreIPC.maxQuotaWait).contains(maxWaitSeconds) else {
            throw CoreError.invalidState("Thời gian chờ phải từ 0 đến 24 giờ")
        }
        guard s.run.status == "running" || s.run.status == "paused" else {
            throw CoreError.invalidState("Chỉ đặt chính sách chờ hạn mức cho run đang chạy hoặc tạm dừng.")
        }
        let keys = client.quotaPolicyKeys
        let pending = keys.reserve(run: s.run.id, maxWaitSeconds: maxWaitSeconds)
        pendingQuota = pending
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.QuotaPolicyReceipt
        do {
            receipt = try await client.setQuotaPolicy(s.run.id, key: pending.key, maxWaitSeconds: maxWaitSeconds)
        } catch IPCError.remote(let code, let message) {
            keys.forget(s.run.id)
            if pendingQuota?.key == pending.key { pendingQuota = nil }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if pendingQuota?.key == pending.key {
                pendingQuota?.problem = "Không rõ Core đã lưu chính sách chưa. Lưu lại dùng đúng khoá và giá trị cũ; Core không áp dụng lại chính sách cũ."
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
        keys.forget(s.run.id)
        if pendingQuota?.key == pending.key { pendingQuota = nil }
        // Read the current policy back: a replayed receipt may describe an older change.
        if started == generation, let fresh = snapshot { try? await loadQuota(fresh, generation: started) }
        await reread(generation: started)
        return receipt
    }

    public func discardPendingQuota() {
        guard let pending = pendingQuota else { return }
        client.quotaPolicyKeys.forget(pending.runID)
        pendingQuota = nil
        if snapshot != nil { emit(.desktop(state: render(), entries: [])) }
    }

    /// Recovery facts, only for an interrupted run on a Core that offers them. No provider is called.
    private func loadRecovery(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.health.supports("v1.recovery_status"), fresh.run.status == "interrupted" else {
            recovery = nil
            return
        }
        do {
            let status = try await client.recoveryStatus(fresh.run.id)
            guard started == generation else { return }
            recovery = status
        } catch IPCError.remote {
            guard started == generation else { return }
            recovery = nil
        }
    }

    /// Recovers the displayed interrupted run into its one child, after an explicit request.
    /// The key is saved before sending and reused after a lost reply; an existing child is opened.
    /// Never falls back to an ordinary retry.
    public func recoverSession(runID: String, wave: CoreIPC.RecoveryWave? = nil) async throws -> String {
        let s = try current(runID)
        guard client.health.supports("v1.recover"), client.health.supports("v1.recovery_status") else {
            throw IPCError.unsupported("v1.recover")
        }
        guard !busy, s.run.status == "interrupted" else {
            throw CoreError.invalidState("Chỉ khôi phục được run bị ngắt khi Core dừng")
        }
        let parent = s.run.id
        let keys = client.recoveryKeys
        let status = try await client.recoveryStatus(parent)
        if let child = status.recoveredId {
            keys.forget(parent)
            try await attach(runID: child)
            return String(child)
        }
        guard status.isAvailable else {
            recovery = status
            emit(.desktop(state: render(), entries: []))
            throw CoreError.invalidState(Self.recoveryReason(status.state))
        }
        if let wave, status.waves?.contains(wave) != true {
            throw CoreError.invalidState("Checkpoint đã thay đổi. Hãy đọc lại phiên.")
        }
        let key = keys.reserve(for: parent)
        recoveryProblem = nil
        let started = generation
        let child: CoreIPC.Started
        do {
            child = try await client.recover(parent, key: key, wave: wave)
        } catch IPCError.remote(let code, let message) {
            // Refused: another window may have recovered it already.
            if let id = try? await client.recoveryStatus(parent).recoveredId {
                keys.forget(parent)
                try await attach(runID: id)
                return String(id)
            }
            throw IPCError.remote(code: code, message: message)
        } catch {
            if started == generation {
                recoveryProblem = "Không rõ Core đã tạo run con chưa. Bấm Khôi phục lần nữa: app gửi lại đúng run và khoá cũ, không tạo run thứ hai."
                emit(.desktop(state: render(), entries: []))
            }
            throw error
        }
        keys.forget(parent)
        try await attach(runID: child.id)
        return String(child.id)
    }

    public static func recoveryReason(_ state: String) -> String {
        switch state {
        case "available": "Có thể khôi phục."
        case "recovered": "Run này đã được khôi phục sang một run con."
        case "not_interrupted": "Run không bị ngắt. Xem trạng thái hiện tại của run."
        case "cancellation_requested": "Core đã ghi lệnh huỷ trước khi dừng nên không tiếp tục run này."
        case "no_checkpoint": "Chưa có kế hoạch đã lưu dùng được, hoặc còn một yêu cầu sửa kế hoạch chưa có bản thay thế."
        case "inputs_changed": "Đầu vào trong phạm vi hoặc ghi chú đã chọn cho Lead đã đổi hoặc không đọc được. Kiểm tra lại, rồi tạo run mới với lựa chọn ghi chú mới nếu cần."
        case "retry_required": "Run dùng tóm tắt chia sẻ, quyền trả phí, đội không chỉ dùng CLI, đã bị reviewer từ chối hoặc đã có yêu cầu đổi chỉ dẫn. Dùng Chạy lại run: Lead lập kế hoạch mới, không dùng lại checkpoint."
        default: "Core không cho khôi phục run này (\(state))."
        }
    }

    /// Cards for the displayed run. Older daemons have none and the task views stand alone.
    private func loadAgents(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.health.supports("v1.agents") else {
            agents = nil
            return
        }
        let deck: AgentDeck
        do { deck = try await client.allAgents(fresh.run.id) }
        catch IPCError.remote {
            guard started == generation else { return }
            if agents?.runID != fresh.run.id { agents = nil }
            return
        }
        guard started == generation, deck.runID == fresh.run.id else { return }
        if var current = agents, current.runID == deck.runID {
            current.merge(CoreIPC.AgentsPage(id: deck.runID, throughSeq: deck.throughSeq, lead: deck.lead,
                                             cards: deck.cards, hasMore: false, nextAfter: nil))
            agents = current
        } else {
            agents = deck
        }
    }

    /// Both P8 methods. Without them the app never asks Core to open question gates.
    public nonisolated var supportsQuestions: Bool {
        client.health.supports("v1.questions") && client.health.supports("v1.answer_questions")
    }

    /// The whole question history of the displayed run. Replies for another run are dropped.
    private func loadQuestions(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.health.supports("v1.questions"), fresh.run.interactive == true else {
            questions = nil
            return
        }
        let history: CoreIPC.QuestionHistory
        do { history = try await client.questions(fresh.run.id) }
        catch IPCError.remote {
            guard started == generation else { return }
            if questions?.id != fresh.run.id { questions = nil }
            return
        }
        guard started == generation, history.id == fresh.run.id else { return }
        questions = history
    }

    /// Submits one group. A new answer needs the live, unpaused gate for that exact group and
    /// version. A lost receipt is retried only with the same key and normalized answers.
    @discardableResult
    public func answerQuestions(runID: String, questionID: String, version: Int,
                                answers: [CoreIPC.QuestionAnswer]) async throws -> CoreIPC.AnswerReceipt {
        let s = try current(runID)
        guard supportsQuestions else { throw IPCError.unsupported("v1.answer_questions") }
        let declared = questions?.groups.first { $0.questionId == questionID && $0.version == version }?.questions
            ?? (s.gate?.questionId == questionID ? s.gate?.questions : nil) ?? []
        let answers = CoreIPC.QuestionAnswer.normalized(answers, for: declared)
        let key: String
        if let pending = pendingAnswer, pending.runID == s.run.id, pending.questionId == questionID, pending.version == version {
            guard pending.answers == answers else {
                throw CoreError.invalidState("Còn một lần gửi chưa rõ kết quả. Gửi lại đúng câu trả lời đó hoặc bỏ nó trước.")
            }
            key = pending.key
        } else {
            guard let gate = s.gate, gate.isClarification, gate.questionId == questionID, gate.version == version else {
                throw CoreError.invalidState("Nhóm câu hỏi này không còn chờ trả lời.")
            }
            guard s.run.status == "running" else {
                throw CoreError.invalidState("Run đang tạm dừng hoặc đang dừng. Tiếp tục run rồi gửi câu trả lời.")
            }
            key = "answer-\(s.run.id)-" + UUID().uuidString.lowercased()
            pendingAnswer = PendingAnswer(runID: s.run.id, questionId: questionID, version: version, key: key, answers: answers)
        }
        pendingAnswer?.problem = nil
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.AnswerReceipt
        do {
            receipt = try await client.answerQuestions(s.run.id, questionId: questionID, version: version,
                                                       key: key, answers: answers)
        } catch IPCError.remote(let code, let message) {
            // Core refused it, so nothing was saved. Read the live gate again before anything else.
            if pendingAnswer?.key == key { pendingAnswer = nil }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if pendingAnswer?.key == key {
                pendingAnswer?.problem = "Không rõ Core đã lưu câu trả lời chưa. Gửi lại dùng đúng câu trả lời và khoá cũ."
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
        if pendingAnswer?.key == key { pendingAnswer = nil }
        await reread(generation: started)
        return receipt
    }

    /// Lead P4: private worker dialogue history bounded by snapshot `throughSeq`.
    private func loadWorkerDialogue(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.supportsWorkerDialogue else { workerDialogue = []; return }
        let enabled = fresh.run.workerQuestions == true || !(fresh.workerQuestions ?? []).isEmpty
        guard enabled else { workerDialogue = []; return }
        do {
            let page = try await client.workerDialogue(runID: fresh.run.id, through: fresh.throughSeq)
            guard started == generation, page.id == fresh.run.id else { return }
            workerDialogue = page.items
        } catch IPCError.remote {
            guard started == generation else { return }
            if snapshot?.run.id != fresh.run.id { workerDialogue = [] }
        }
    }

    private var workerAnswerKeys: WorkerAnswerKeys {
        WorkerAnswerKeys(home: client.home.standardizedFileURL.path)
    }

    /// Lead P4: submits validated human answers bound to one exact `(task_id, turn_id, request_id)`.
    /// Never carries a key across attempts; saves uncertain payload for explicit receipt recovery.
    @discardableResult
    public func answerWorkerQuestion(runID: String, taskID: String, turnID: Int64, requestID: String,
                                     answers: [CoreIPC.QuestionAnswer],
                                     explicitKey: String? = nil) async throws -> CoreIPC.WorkerAnswerReceipt {
        let s = try current(runID)
        guard client.supportsWorkerAnswer else { throw IPCError.unsupported("v1.worker_answer") }
        let storageKey = CoreIPC.WorkerQuestionGroup.storageKey(taskID: taskID, turnID: turnID, requestID: requestID)
        let liveGroup = (s.workerQuestions ?? []).first {
            $0.taskId == taskID && $0.turnId == turnID && $0.requestId == requestID
        }
        let declared = liveGroup?.questions ?? []
        let normalized = declared.isEmpty ? answers : CoreIPC.QuestionAnswer.normalized(answers, for: declared)

        let key: String
        if let saved = pendingWorkerAnswers[storageKey], saved.runID == s.run.id {
            guard saved.answers == normalized else {
                throw CoreError.invalidState("Còn một câu trả lời chưa rõ kết quả cho lượt này. Hãy gửi lại đúng nội dung cũ hoặc bỏ yêu cầu đó trước.")
            }
            key = saved.key
        } else {
            guard liveGroup != nil else {
                throw CoreError.invalidState("Câu hỏi của worker này không còn hiệu lực.")
            }
            guard s.run.status == "running" else {
                throw CoreError.invalidState("Run đang tạm dừng hoặc đã dừng. Tiếp tục run trước khi trả lời worker.")
            }
            guard let turn = (s.turns ?? []).first(where: { $0.taskId == taskID && $0.turnId == turnID }),
                  !turn.paused && !turn.stopping else {
                throw CoreError.invalidState("Lượt worker đang tạm dừng hoặc đang dừng nên chưa nhận câu trả lời.")
            }
            key = explicitKey ?? "wanswer-\(s.run.id)-\(turnID)-" + UUID().uuidString.lowercased()
            let record = CoreIPC.WorkerAnswerOutstanding(
                runID: s.run.id, taskID: taskID, turnID: turnID, requestID: requestID,
                key: key, answers: normalized
            )
            pendingWorkerAnswers[storageKey] = record
            workerAnswerKeys.save(record)
        }
        pendingWorkerAnswers[storageKey]?.problem = nil
        emit(.desktop(state: render(), entries: []))
        let started = generation
        do {
            let receipt = try await client.workerAnswer(
                runID: s.run.id, taskID: taskID, turnID: turnID, requestID: requestID,
                key: key, answers: normalized
            )
            if pendingWorkerAnswers[storageKey]?.key == key {
                pendingWorkerAnswers[storageKey] = nil
                workerAnswerKeys.forget(runID: s.run.id, storageKey: storageKey)
            }
            await reread(generation: started)
            return receipt
        } catch IPCError.remote(let code, let message) {
            if pendingWorkerAnswers[storageKey]?.key == key {
                pendingWorkerAnswers[storageKey] = nil
                workerAnswerKeys.forget(runID: s.run.id, storageKey: storageKey)
            }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if var uncertain = pendingWorkerAnswers[storageKey], uncertain.key == key {
                uncertain.problem = "Chưa rõ Core đã lưu câu trả lời của bạn cho worker chưa. Gửi lại dùng đúng khoá và nội dung cũ."
                pendingWorkerAnswers[storageKey] = uncertain
                workerAnswerKeys.save(uncertain)
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
    }

    /// Lead P4: explicit receipt recovery for one saved uncertain `v1.worker_answer`.
    @discardableResult
    public func retryWorkerAnswer(runID: String, storageKey: String) async throws -> CoreIPC.WorkerAnswerReceipt {
        let s = try current(runID)
        guard let saved = pendingWorkerAnswers[storageKey], saved.runID == s.run.id else {
            throw CoreError.invalidState("Không còn yêu cầu trả lời worker nào chưa rõ kết quả.")
        }
        return try await answerWorkerQuestion(
            runID: runID, taskID: saved.taskID, turnID: saved.turnID, requestID: saved.requestID,
            answers: saved.answers, explicitKey: saved.key
        )
    }

    /// Lead P4: discards an uncertain worker answer without sending anything to Core.
    public func discardWorkerAnswer(runID: String, storageKey: String) {
        guard let id = Int64(runID) else { return }
        pendingWorkerAnswers[storageKey] = nil
        workerAnswerKeys.forget(runID: id, storageKey: storageKey)
        if snapshot?.run.id == id { emit(.desktop(state: render(), entries: [])) }
    }

    /// All three P12 methods. Without them the app never offers local tools.
    public nonisolated var supportsLocalTools: Bool { client.supportsLocalTools }

    /// Adapters and request summaries of a run that opted in, plus the private preview of its live gate.
    /// Read again on every full refresh, so a reconnect sees the current state.
    private func loadTools(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.supportsLocalTools, fresh.run.localTools == true else {
            (tools, toolPreview) = (nil, nil)
            return
        }
        let view: CoreIPC.ToolsView
        do { view = try await client.tools(fresh.run.id) }
        catch IPCError.remote {
            guard started == generation else { return }
            if tools?.id != fresh.run.id { tools = nil }
            return
        }
        guard started == generation, view.id == fresh.run.id else { return }
        tools = view
        guard let gate = fresh.gate, gate.isTool, let request = gate.requestId else {
            toolPreview = nil
            return
        }
        if let preview = toolPreview, preview.id == fresh.run.id, preview.requestId == request,
           preview.version == gate.version { return }
        do {
            let preview = try await client.toolRequest(fresh.run.id, requestId: request)
            guard started == generation else { return }
            toolPreview = preview.version == gate.version && preview.state == "pending" ? preview : nil
        } catch IPCError.remote {
            guard started == generation else { return }
            toolPreview = nil
        }
    }

    /// Records one decision for the live tool gate the person reviewed. A lost receipt is retried
    /// only with the same key and choice; Core answers that with the original receipt. Never automatic.
    @discardableResult
    public func decideTool(runID: String, requestID: String, version: Int,
                           decision: CoreIPC.ToolDecision) async throws -> CoreIPC.ToolReceipt {
        let s = try current(runID)
        guard client.supportsLocalTools else { throw IPCError.unsupported("v1.decide_tool") }
        let key: String
        if let pending = pendingTool, pending.runID == s.run.id, pending.requestId == requestID, pending.version == version {
            guard pending.decision == decision else {
                throw CoreError.invalidState("Còn một quyết định chưa rõ kết quả. Gửi lại đúng lựa chọn đó hoặc bỏ nó trước.")
            }
            key = pending.key
        } else {
            guard let gate = s.gate, gate.isTool, gate.requestId == requestID, gate.version == version,
                  let preview = toolPreview, preview.id == s.run.id, preview.requestId == requestID, preview.version == version
            else { throw CoreError.invalidState("Yêu cầu tra cứu này không còn chờ quyết định.") }
            guard s.run.status == "running" else {
                throw CoreError.invalidState("Run đang tạm dừng hoặc đang dừng. Tiếp tục run rồi quyết định.")
            }
            key = "tool-\(s.run.id)-" + UUID().uuidString.lowercased()
            pendingTool = PendingToolDecision(runID: s.run.id, requestId: requestID, version: version,
                                              decision: decision, key: key)
        }
        pendingTool?.problem = nil
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.ToolReceipt
        do {
            receipt = try await client.decideTool(s.run.id, requestId: requestID, version: version, key: key, decision: decision)
        } catch IPCError.remote(let code, let message) {
            // Core refused it. A changed pin or input may have expired the gate: read it again, never resubmit.
            if pendingTool?.key == key { pendingTool = nil }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if pendingTool?.key == key {
                pendingTool?.problem = "Không rõ Core đã ghi quyết định chưa. Gửi lại dùng đúng lựa chọn và khoá cũ."
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
        if pendingTool?.key == key { pendingTool = nil }
        await reread(generation: started)
        return receipt
    }

    /// All four P14 methods. Without them the app never offers notes or budgets.
    public nonisolated var supportsMemory: Bool { client.supportsMemory }

    /// The person must be able to see every setting of the policy they approve. Requesting changes or
    /// cancelling stays possible.
    static func requireReviewable(_ policy: CoreIPC.ExecutionPolicy?) throws {
        guard let policy, !policy.isRepresentable else { return }
        throw IPCError.workerPolicy("Kế hoạch dùng lịch thực thi có thiết lập bản app này không hiểu: \(policy.unrepresentable.joined(separator: ", ")). Không duyệt được ở đây; bạn vẫn có thể yêu cầu sửa hoặc hủy run.")
    }

    /// Approval also needs the gate to show the run's own policy and, for a budgeted run, a connection
    /// that advertises run budgets. A request for changes or a cancel stays possible either way.
    static func requireApprovable(gate: CoreIPC.ExecutionPolicy?, run: CoreIPC.ExecutionPolicy?, support: WorkerSupport) throws {
        try requireReviewable(gate)
        try requireReviewable(run)
        if run?.normalized != gate?.normalized {
            throw IPCError.workerPolicy("Lịch thực thi ở bước duyệt khác với lịch run đã lưu. Không duyệt được; yêu cầu sửa hoặc hủy run.")
        }
        if let gate, gate.runBudget != nil {
            let issues = support.issues(gate)
            guard issues.isEmpty else { throw IPCError.workerPolicy(issues.joined(separator: " ")) }
        }
    }

    /// I2: what this connection accepts for new worker policies.
    public nonisolated var workerSupport: WorkerSupport { client.workerSupport }

    /// D/E: Core accepts an execution policy and reports usage.
    public nonisolated var supportsExecutionPolicy: Bool { client.supportsExecutionPolicy }
    /// F: private task worktrees and their read methods.
    public nonisolated var supportsTaskWorktrees: Bool { client.supportsTaskWorktrees }

    /// Read on demand only. Never contacts a provider.
    public func executionReport(runID: String) async throws -> CoreIPC.ExecutionReport {
        try await client.executionReport(current(runID).run.id)
    }

    /// File statistics per completed attempt. No source text.
    public func taskWorkspaces(runID: String) async throws -> CoreIPC.TaskWorkspaces {
        try await client.taskWorkspaces(current(runID).run.id)
    }

    /// One file's diff after an explicit selection. The caller shows it and keeps no copy.
    public func taskDiff(runID: String, seq: Int64, path: String) async throws -> CoreIPC.TaskDiff {
        try await client.taskDiff(current(runID).run.id, seq: seq, path: path)
    }

    /// Counts and IDs only; Core never returns the prompt. A failed read keeps the last value.
    private func loadBudget(_ fresh: CoreIPC.Snapshot, generation started: Int) async {
        guard client.supportsMemory else {
            budget = nil
            return
        }
        guard let value = try? await client.contextBudget(fresh.run.id), started == generation else { return }
        budget = value
    }

    /// All three P13 methods. Without them the app never offers structural replanning.
    public nonisolated var supportsStructuralReplans: Bool { client.supportsStructuralReplans }

    /// Every structural request the timeline named, plus the live gate's. Settled requests are read once.
    private func loadReplans(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        guard client.supportsStructuralReplans, fresh.run.structuralReplans == true else {
            replans = [:]
            return
        }
        let keys = client.replanKeys
        pendingProposal = keys.pending(for: fresh.run.id, proposal: true).map { saved in
            var saved = saved
            saved.problem = pendingProposal?.key == saved.key ? pendingProposal?.problem : "Không rõ Core đã nhận đề xuất này chưa. Gửi lại đúng nội dung hoặc bỏ nó."
            return saved
        }
        pendingReplanDecision = keys.pending(for: fresh.run.id, proposal: false).map { saved in
            var saved = saved
            saved.problem = pendingReplanDecision?.key == saved.key ? pendingReplanDecision?.problem : "Không rõ Core đã ghi quyết định này chưa. Gửi lại đúng lựa chọn hoặc bỏ nó."
            return saved
        }
        var ids = Set(replanSeqs.keys)
        if fresh.gate?.isReplan == true, let id = fresh.gate?.requestId { ids.insert(id) }
        for id in ids.sorted() {
            if let known = replans[id], known.id == fresh.run.id, !known.isOpen, fresh.gate?.requestId != id { continue }
            do {
                let view = try await client.replan(fresh.run.id, requestId: id)
                guard started == generation else { return }
                replans[id] = view
            } catch IPCError.remote {
                guard started == generation else { return }
            }
        }
    }

    /// Submits one structural request with a key saved before sending. A lost reply is resent
    /// only by the person, with the same text and key; Core answers with the original receipt.
    @discardableResult
    public func proposeReplan(runID: String, text: String) async throws -> CoreIPC.ReplanReceipt {
        let s = try current(runID)
        guard client.supportsStructuralReplans else { throw IPCError.unsupported("v1.propose_replan") }
        guard RustCoreClient.fitsReplanText(text) else {
            throw CoreError.invalidState("Đề xuất trống, có ký tự NUL hoặc dài quá \(CoreIPC.maxReplanText) byte UTF-8.")
        }
        let keys = client.replanKeys
        if let saved = keys.pending(for: s.run.id, proposal: true) {
            guard saved.text == text else {
                throw CoreError.invalidState("Còn một đề xuất chưa rõ đã tới Core chưa. Gửi lại đúng đề xuất đó hoặc bỏ nó trước.")
            }
        } else {
            guard s.run.status == "running", s.canProposeReplan == true else {
                throw CoreError.invalidState("Lúc này chưa đề xuất được. Core chỉ nhận đề xuất giữa các đợt, khi không có cổng hay yêu cầu nào đang chờ.")
            }
        }
        let command = keys.reserveProposal(run: s.run.id, text: text)
        pendingProposal = command
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.ReplanReceipt
        do {
            receipt = try await client.proposeReplan(s.run.id, key: command.key, text: text)
        } catch IPCError.remote(let code, let message) {
            keys.forget(s.run.id, proposal: true)
            if pendingProposal?.key == command.key { pendingProposal = nil }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if pendingProposal?.key == command.key {
                pendingProposal?.problem = "Không rõ Core đã nhận đề xuất chưa. Gửi lại dùng đúng nội dung và khoá cũ."
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
        keys.forget(s.run.id, proposal: true)
        if pendingProposal?.key == command.key { pendingProposal = nil }
        replans[receipt.requestId] = nil
        if replanSeqs[receipt.requestId] == nil, s.run.id == snapshot?.run.id { replanSeqs[receipt.requestId] = .max }
        await reread(generation: started)
        return receipt
    }

    /// Accepts or rejects the frozen preview the person reviewed. Only the matching live gate is
    /// decided; a proposal that needs new grants can only be rejected.
    @discardableResult
    public func decideReplan(runID: String, requestID: String, version: Int,
                             decision: CoreIPC.ReplanDecision) async throws -> CoreIPC.ReplanReceipt {
        let s = try current(runID)
        guard client.supportsStructuralReplans else { throw IPCError.unsupported("v1.decide_replan") }
        let keys = client.replanKeys
        if let saved = keys.pending(for: s.run.id, proposal: false), saved.requestId == requestID, saved.version == version {
            guard saved.decision == decision else {
                throw CoreError.invalidState("Còn một quyết định chưa rõ kết quả. Gửi lại đúng lựa chọn đó hoặc bỏ nó trước.")
            }
        } else {
            guard let gate = s.gate, gate.isReplan, gate.requestId == requestID, gate.version == version,
                  let view = replans[requestID], view.id == s.run.id, view.state == "pending", view.version == version
            else { throw CoreError.invalidState("Đề xuất này không còn chờ quyết định.") }
            guard s.run.status == "running" else {
                throw CoreError.invalidState("Run đang tạm dừng hoặc đang dừng. Tiếp tục run rồi quyết định.")
            }
            if decision == .accept, !view.applicable {
                throw CoreError.invalidState("Đề xuất này cần quyền, vai trò hay test mới. Chỉ có thể từ chối; tạo run mới riêng nếu cần.")
            }
        }
        let command = keys.reserveDecision(run: s.run.id, requestId: requestID, version: version, decision: decision)
        pendingReplanDecision = command
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.ReplanReceipt
        do {
            receipt = try await client.decideReplan(s.run.id, requestId: requestID, version: version,
                                                    key: command.key, decision: decision)
        } catch IPCError.remote(let code, let message) {
            keys.forget(s.run.id, proposal: false)
            if pendingReplanDecision?.key == command.key { pendingReplanDecision = nil }
            await reread(generation: started)
            throw IPCError.remote(code: code, message: message)
        } catch {
            if pendingReplanDecision?.key == command.key {
                pendingReplanDecision?.problem = "Không rõ Core đã ghi quyết định chưa. Gửi lại dùng đúng lựa chọn và khoá cũ."
                if started == generation { emit(.desktop(state: render(), entries: [])) }
            }
            throw error
        }
        keys.forget(s.run.id, proposal: false)
        if pendingReplanDecision?.key == command.key { pendingReplanDecision = nil }
        await reread(generation: started)
        return receipt
    }

    /// Forget an unknown structural command. Core still refuses a conflicting second command.
    public func discardPendingReplan(proposal: Bool) {
        guard let run = snapshot?.run.id else { return }
        client.replanKeys.forget(run, proposal: proposal)
        if proposal { pendingProposal = nil } else { pendingReplanDecision = nil }
        emit(.desktop(state: render(), entries: []))
    }

    /// Forget an unknown decision. Core still refuses a second decision if the first one was recorded.
    public func discardPendingTool() {
        guard pendingTool != nil else { return }
        pendingTool = nil
        if snapshot != nil { emit(.desktop(state: render(), entries: [])) }
    }

    /// Forget an unknown outcome. Core still refuses a second answer if the first one was saved.
    public func discardPendingAnswer() {
        guard pendingAnswer != nil else { return }
        pendingAnswer = nil
        if snapshot != nil { emit(.desktop(state: render(), entries: [])) }
    }

    /// The live snapshot and question history after a question command.
    private func reread(generation started: Int) async {
        guard started == generation else { return }
        try? await refresh()
        guard started == generation, let snapshot else { return }
        try? await loadQuestions(snapshot, generation: started)
        guard started == generation else { return }
        try? await loadTools(snapshot, generation: started)
        guard started == generation else { return }
        try? await loadReplans(snapshot, generation: started)
        guard started == generation else { return }
        emit(.desktop(state: render(), entries: []))
    }

    /// Reads the page before the oldest loaded message, pinned to the first page's sequence.
    public func loadOlderChat() async throws {
        guard let current = thread, let before = current.nextBefore else { return }
        let started = generation
        let page = try await client.conversation(current.runID, before: before, through: current.olderThrough)
        guard started == generation, thread?.runID == page.id else { return }
        thread?.mergeOlder(page)
        emit(.desktop(state: render(), entries: []))
    }

    /// Sends one question with a stable key. A lost reply keeps the key and exact text for a
    /// manual retry, which Core answers with the original receipt. Never retried automatically.
    @discardableResult
    public func sendChat(runID: String, text: String) async throws -> CoreIPC.ChatReceipt {
        let s = try current(runID)
        guard let open = thread, open.runID == s.run.id else {
            throw CoreError.invalidState("Run này chưa có hội thoại với Lead")
        }
        if let unsent = open.unsent, unsent.text != text {
            throw CoreError.invalidState("Còn một tin chưa rõ đã tới Core chưa. Gửi lại hoặc bỏ tin đó trước.")
        }
        guard open.fits(text) else {
            throw CoreError.invalidState("Tin nhắn trống, có ký tự NUL hoặc dài quá \(open.maxTextBytes) byte UTF-8")
        }
        let key = open.unsent?.key ?? ChatThread.newKey(run: open.runID)
        thread?.unsent = UnsentChat(key: key, text: text)
        emit(.desktop(state: render(), entries: []))
        let started = generation
        let receipt: CoreIPC.ChatReceipt
        do {
            receipt = try await client.chat(open.runID, key: key, text: text)
        } catch IPCError.remote(let code, let message) {
            // Core refused it: nothing was queued, so the key is spent. The composer keeps the text.
            if started == generation, thread?.unsent?.key == key {
                thread?.unsent = nil
                emit(.desktop(state: render(), entries: []))
            }
            throw IPCError.remote(code: code, message: message)
        } catch {
            if started == generation, thread?.unsent?.key == key {
                thread?.unsent?.problem = "Không rõ Core đã nhận tin chưa. Gửi lại dùng đúng nội dung và khoá cũ, không tạo tin thứ hai."
                emit(.desktop(state: render(), entries: []))
            }
            throw error
        }
        guard started == generation, thread?.runID == receipt.id else { return receipt }
        if thread?.unsent?.key == key { thread?.unsent = nil }
        if let snapshot { try? await loadConversation(snapshot, generation: started) }
        guard started == generation else { return receipt }
        emit(.desktop(state: render(), entries: []))
        return receipt
    }

    /// Forget an unresolved send. Its outcome stays unknown; the thread shows it if Core queued it.
    public func discardUnsentChat() {
        guard thread?.unsent != nil else { return }
        thread?.unsent = nil
        if snapshot != nil { emit(.desktop(state: render(), entries: [])) }
    }

    /// Only a tested run waiting for a person has a manifest. Errors discard the preview.
    private func loadCandidate(_ fresh: CoreIPC.Snapshot, generation started: Int) async throws {
        try await loadShip(fresh)
        guard started == generation else { return }
        guard fresh.run.status == "awaiting_human", fresh.run.test != nil else {
            (manifest, evidence, files, candidateProblem) = (nil, nil, [], nil)
            return
        }
        do {
            let changes = try await client.changes(fresh.run.id)
            if changes.digest == manifest?.digest, candidateProblem == nil { candidateCheckedAt = Date(); return }
            let proof = try await client.evidence(changes)
            var loaded: [FileChange] = []
            for file in changes.files {
                let diff = try await client.diff(changes, path: file.path)
                let lines = diff.split(separator: "\n").dropFirst(2)
                loaded.append(.init(path: file.path, added: lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count,
                                    removed: lines.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count, diff: diff))
            }
            guard started == generation else { return }
            (manifest, evidence, files, candidateProblem) = (changes, proof, loaded, nil)
        } catch IPCError.remote(_, let message) {
            (manifest, evidence, files, candidateProblem) = (nil, nil, [], message)
        }
        candidateCheckedAt = Date()
    }

    /// Source files can change without a new event. Re-read the manifest every few seconds.
    private func recheckCandidate(_ started: Int) async throws {
        guard let snapshot, snapshot.run.status == "awaiting_human", snapshot.run.test != nil,
              Date().timeIntervalSince(candidateCheckedAt) > 4 else { return }
        let before = (manifest?.digest, candidateProblem, ship)
        try await loadCandidate(snapshot, generation: started)
        guard started == generation, before != (manifest?.digest, candidateProblem, ship) else { return }
        // The candidate moved, so the Git answer and draft may be out of date too.
        try await loadGit(snapshot, generation: started)
        guard started == generation else { return }
        emit(.desktop(state: render(), entries: []))
    }

    private func invalidateCandidate(_ message: String) {
        (manifest, evidence, files, candidateProblem) = (nil, nil, [], message)
        if let old = ship {
            ship = CoreIPC.Ship(id: old.id, status: old.status, state: "stale", canExport: false, test: old.test,
                                fileCount: old.fileCount, testedDigest: old.testedDigest, digest: old.digest)
        }
        draft = nil
        candidateCheckedAt = Date()
        if snapshot != nil { emit(.desktop(state: render(), entries: [])) }
    }

    /// Show another run of this service. Nothing is dispatched; the run's gate is restored from Core.
    public func attach(runID id: Int64) async throws {
        guard id > 0 else { throw IPCError.invalidRequest }
        let run = try await client.run(id)
        generation += 1
        runID = id
        project = URL(filePath: run.project)
        reset()
        pendingWorkerAnswers = workerAnswerKeys.pending(for: id)
        if !busy { try await refresh() }
    }

    private func reset() {
        snapshot = nil
        projection = Projection()
        (manifest, evidence, files, candidateProblem) = (nil, nil, [], nil)
        ship = nil
        (git, gitProblem, draft, github, tracking) = (nil, nil, nil, nil, nil)
        thread = nil
        questions = nil
        agents = nil
        (recovery, recoveryProblem) = (nil, nil)
        (previews, pendingSteer, decisionProblem, steerOutcome) = (nil, nil, nil, nil)
        (quota, pendingQuota) = (nil, nil)
        (tools, toolPreview, pendingTool) = (nil, nil, nil)
        toolSeqs = [:]
        (replans, replanSeqs, replanAuthors) = ([:], [:], [:])
        (pendingProposal, pendingReplanDecision) = (nil, nil)
        budget = nil
        workerDialogue = []
        pendingWorkerAnswers = [:]
        timelineAfter = 0
        candidateCheckedAt = .distantPast
    }

    public func openProject(at url: URL) async throws {
        guard url.isFileURL, snapshot.map({ !RunFacts.active($0.run.status) }) ?? true else {
            throw CoreError.invalidState("Run đang hoạt động. Tạm dừng hoặc hủy trước khi mở dự án khác")
        }
        var info = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &info), info.boolValue else {
            throw CoreError.invalidState("Thư mục dự án không tồn tại")
        }
        generation += 1
        project = url
        runID = nil
        reset()
    }

    public func createRun(_ draft: RunDraft) async throws -> String {
        guard !busy, snapshot.map({ !RunFacts.active($0.run.status) }) ?? true else {
            throw CoreError.invalidState("Run đang hoạt động")
        }
        guard draft.problems.isEmpty else { throw CoreError.invalidState(draft.problems.joined(separator: " ")) }
        if !draft.leadNotes.isEmpty, !client.supportsMemory {
            throw CoreError.invalidState("Core này chưa hỗ trợ ghi chú dự án. Bỏ ghi chú đã chọn hoặc cập nhật Core.")
        }
        if let policy = draft.submittedPolicy {
            let issues = client.workerSupport.issues(policy, team: draft.team)
            if !issues.isEmpty { throw CoreError.invalidState(issues.joined(separator: " ")) }
        }
        if draft.structuralReplans, !client.supportsStructuralReplans {
            throw CoreError.invalidState("Core này chưa hỗ trợ đổi cấu trúc đồ thị. Tắt tuỳ chọn hoặc cập nhật Core.")
        }
        if draft.localTools, !supportsLocalTools {
            throw CoreError.invalidState("Core này chưa hỗ trợ công cụ cục bộ. Tắt tuỳ chọn tra cứu hoặc cập nhật Core.")
        }
        if draft.askQuestions, !supportsQuestions {
            throw CoreError.invalidState("Core này chưa hỗ trợ câu hỏi làm rõ. Tắt tuỳ chọn Lead hỏi lại hoặc cập nhật Core.")
        }
        let job = try draft.job(key: UUID().uuidString, project: project)
        // Reuse the identical key and payload only after an uncertain submission outcome.
        if let pending, pending.goal == job.goal, pending.project == job.project, pending.team == job.team,
           pending.test == job.test, pending.rehearsal == job.rehearsal, pending.coordinated == job.coordinated,
           pending.manualRecovery == job.manualRecovery, pending.interactiveQuestions == job.interactiveQuestions,
           pending.localTools == job.localTools, pending.structuralReplans == job.structuralReplans,
           pending.leadNotes == job.leadNotes, pending.executionPolicy == job.executionPolicy, pending.parent == nil {
            return try await launch(pending)
        }
        return try await launch(job)
    }

    /// Development shortcut kept for the launch variables: the preset and mode chosen at launch.
    public func createRun(goal: String, presetID: String, mode selection: RunMode) async throws -> String {
        guard presetID == preset else { throw CoreError.invalidState("Preset không khớp") }
        let requested = selection == .rehearsal ? CoreIPC.Mode.rehearse : mode
        let test: String = switch requested {
        case .develop(let path), .coordinate(let path): path
        default: ""
        }
        return try await createRun(RunDraft(goal: goal, preset: preset, team: team, mode: requested.desktop, test: test,
                                            manualRecovery: manualRecovery && requested.desktop == .coordinate))
    }

    private func launch(_ job: CoreIPC.Job) async throws -> String {
        busy = true
        defer { busy = false }
        pending = job
        let started = try await client.start(job)
        generation += 1
        runID = started.id
        project = URL(filePath: job.project)
        reset()
        pending = nil
        return String(started.id)
    }

    private func current(_ expected: String? = nil) throws -> CoreIPC.Snapshot {
        guard let snapshot, expected == nil || expected == String(snapshot.run.id) else { throw IPCError.invalidRequest }
        return snapshot
    }

    /// Pin commands to the gate the user saw, even when another window is polling.
    public func submitPlan(runID: String, version: Int, note: String? = nil) async throws {
        let s = try current(runID)
        guard s.gate?.kind == "plan", s.gate?.version == version else {
            throw CoreError.invalidState("Kế hoạch đã đổi phiên bản. Xem bản mới trước khi quyết định")
        }
        if note == nil { try Self.requireApprovable(gate: s.gate?.executionPolicy, run: s.run.executionPolicy, support: client.workerSupport) }
        if let note { try await client.requestPlanChange(s.run.id, version: version, note: note) }
        else { try await client.approvePlan(s.run.id, version: version) }
    }

    public func controlRun(runID: String, action: RustCoreClient.Control) async throws {
        _ = try await client.control(action, runID: current(runID).run.id)
    }

    public func approvePlan(runID: String) async throws {
        let s = try current(runID)
        guard let gate = s.gate, gate.kind == "plan" else { throw IPCError.invalidRequest }
        try Self.requireApprovable(gate: gate.executionPolicy, run: s.run.executionPolicy, support: client.workerSupport)
        try await client.approvePlan(s.run.id, version: gate.version)
    }

    public func requestPlanChange(runID: String, note: String) async throws {
        let s = try current(runID)
        guard let gate = s.gate, gate.kind == "plan" else { throw IPCError.invalidRequest }
        try await client.requestPlanChange(s.run.id, version: gate.version, note: note)
    }

    public func sendLeadMessage(runID: String, text: String) async throws {
        try await client.sendLeadMessage(current(runID).run.id, text: text)
    }

    /// Pick one of the recovery gate's offered workers. Never an arbitrary model.
    public func recover(runID: String, version: Int, taskID: String, worker: String) async throws {
        let s = try current(runID)
        guard let gate = s.gate, gate.kind == "recovery", gate.version == version, gate.taskId == taskID else {
            throw CoreError.invalidState("Lựa chọn khôi phục đã hết hạn")
        }
        try await client.recover(s.run.id, gate: gate, worker: worker)
    }

    public func retryTask(taskID: String, model: String, from start: RetryStart) async throws {
        let s = try current()
        guard start == .scratch else { throw CoreError.invalidState("Core chỉ dùng checkpoint hợp lệ") }
        if let gate = s.gate, gate.kind == "recovery", gate.taskId == taskID {
            try await client.recover(s.run.id, gate: gate, worker: model)
        } else {
            guard model == "retry-run" else { throw IPCError.invalidRequest }
            _ = try await retryRun(runID: String(s.run.id), shareHandoff: false)
        }
    }

    /// The prior handoff, to preview before sharing it with a replacement Lead.
    public func handoffPreview(runID: String) async throws -> String {
        try await client.handoff(current(runID).run.id)
    }

    /// An explicit retry of a failed, interrupted or cancelled run, even before planning.
    public func retryRun(runID: String, shareHandoff: Bool) async throws -> String {
        let run = try current(runID).run
        guard !busy, ["interrupted", "failed", "cancelled"].contains(run.status) else {
            throw CoreError.invalidState("Chỉ chạy lại run đã lỗi, bị ngắt hoặc đã hủy")
        }
        if let pending, pending.parent == run.id, pending.shareHandoff == shareHandoff {
            // Same key and payload after an uncertain reply, but only to a connection that still accepts it.
            if let policy = pending.executionPolicy {
                let issues = client.workerSupport.issues(policy, team: pending.team)
                guard issues.isEmpty else { throw IPCError.workerPolicy(issues.joined(separator: " ")) }
            }
            return try await launch(pending)
        }
        let job = try Self.retryJob(for: run, key: UUID().uuidString, shareHandoff: shareHandoff,
                                    questions: supportsQuestions, support: client.workerSupport)
        return try await launch(job)
    }

    /// The child job of an explicit retry: the parent's project, goal, team, mode, test and the execution
    /// policy the person reviewed, under a new key. Core reuses checkpoints only for the same policy
    /// (LEAD-EXECUTION.md). A Core that cannot honor that policy gets no request, so the parent stays
    /// as it is. A run without a policy is retried without one. Local tools, structural replans and
    /// note references are never carried: the person turns them on again in a new, reviewed run.
    static func retryJob(for run: CoreIPC.Run, key: String, shareHandoff: Bool, questions: Bool,
                         policy: Bool, worktrees: Bool) throws -> CoreIPC.Job {
        try retryJob(for: run, key: key, shareHandoff: shareHandoff, questions: questions,
                     support: WorkerSupport(executionPolicy: policy, taskWorktrees: worktrees))
    }

    /// The retry resends the stored policy unchanged, so the connection must accept every setting in it,
    /// pins for the same team included. A policy this build cannot represent is never resent.
    static func retryJob(for run: CoreIPC.Run, key: String, shareHandoff: Bool, questions: Bool,
                         support: WorkerSupport) throws -> CoreIPC.Job {
        if let reviewed = run.executionPolicy {
            guard support.executionPolicy else { throw IPCError.unsupported("v1.execution_report") }
            guard !reviewed.usesWorktrees || support.taskWorktrees else { throw IPCError.unsupported("v1.task_workspaces") }
            let issues = support.issues(reviewed, team: run.team)
            guard issues.isEmpty else { throw IPCError.workerPolicy(issues.joined(separator: " ")) }
        }
        return try CoreIPC.Job(key: key, project: URL(filePath: run.project), goal: run.goal,
                               team: run.team, mode: run.mode, parent: run.id, shareHandoff: shareHandoff,
                               interactive: true, manualRecovery: run.manualRecovery == true,
                               interactiveQuestions: run.interactiveQuestions == true && questions,
                               executionPolicy: run.executionPolicy)
    }

    /// Bind turn controls to the turn the person saw.
    public func controlTurn(runID: String, taskID: String, turnID: Int64, action: RustCoreClient.TurnAction) async throws {
        let s = try current(runID)
        guard let turn = s.turns?.first(where: { $0.taskId == taskID && $0.turnId == turnID }) else {
            throw CoreError.invalidState("Lượt này đã kết thúc")
        }
        try await client.control(s.run.id, turn: turn, action: action)
    }

    public func controlTask(_ taskID: String, _ action: RustCoreClient.TurnAction) async throws {
        let s = try current()
        guard let turn = s.turns?.first(where: { $0.taskId == taskID }) else { throw CoreError.unknownTask(taskID) }
        try await client.control(s.run.id, turn: turn, action: action)
    }

    public func stopTurn(taskID: String) async throws { try await controlTask(taskID, .stop) }

    public func cancelTask(taskID: String) async throws { try await controlTask(taskID, .cancel) }

    /// Selected findings must belong to the displayed task on the open correction gate.
    public func correct(runID: String, version: Int, taskID: String, findingIDs: [String], note: String) async throws {
        let s = try current(runID)
        guard let gate = s.gate, gate.kind == "correction", gate.version == version else {
            throw CoreError.invalidState("Review đã đổi. Xem kết quả mới trước khi gửi")
        }
        let allowed = Set(gate.correctable(for: taskID, tasks: Set(s.graph?.tasks.map(\.id) ?? []),
                                           canAssign: client.health.canAssignFindings).map(\.id))
        guard !findingIDs.isEmpty, Set(findingIDs).count == findingIDs.count, findingIDs.allSatisfy(allowed.contains) else {
            throw CoreError.invalidState("Chỉ chọn mục review của tác vụ \(taskID)")
        }
        try await client.correct(s.run.id, version: version, taskID: taskID, findingIDs: findingIDs, note: note)
    }

    public func sendCorrection(taskID: String, findingIDs: [String], note: String) async throws {
        let s = try current()
        guard let gate = s.gate, gate.kind == "correction" else { throw IPCError.invalidRequest }
        try await correct(runID: String(s.run.id), version: gate.version, taskID: taskID, findingIDs: findingIDs, note: note)
    }

    /// The candidate is run-level. Use decideCandidate.
    public func acceptProposal(taskID: String) async throws {
        throw CoreError.invalidState("Chấp nhận hoặc từ chối cả ứng viên, không theo từng tác vụ")
    }

    public func rejectProposal(taskID: String) async throws {
        throw CoreError.invalidState("Chấp nhận hoặc từ chối cả ứng viên, không theo từng tác vụ")
    }

    /// Accept or reject the whole reviewed candidate the person saw.
    public func decideCandidate(runID: String, digest: String, accept: Bool) async throws {
        let s = try current(runID)
        guard let manifest, manifest.id == s.run.id, manifest.digest == digest,
              ship?.digest.map({ $0 == digest }) ?? true else {
            throw CoreError.invalidState("Ứng viên đã đổi hoặc không còn hợp lệ")
        }
        do { try await client.decide(manifest, accept: accept) }
        catch IPCError.remote(_, let message) { invalidateCandidate(message); throw IPCError.remote(code: 0, message: message) }
    }

    /// Fresh Core patch bytes for the accepted candidate. Nothing is written to the project.
    /// With `v1.export_patch`, Core revalidates the selection and the hash is checked here.
    public func acceptedPatch(runID: String) async throws -> String {
        if client.health.supports("v1.export_patch"), let s = snapshot, String(s.run.id) == runID {
            guard let ship, ship.state == "ready", ship.canExport, let digest = ship.digest else {
                throw CoreError.invalidState("Core chưa cho xuất: ứng viên chưa được chọn hoặc không còn hợp lệ")
            }
            do { return try await client.exportPatch(s.run.id, digest: digest).patch }
            catch IPCError.remote(_, let message) { invalidateCandidate(message); throw IPCError.remote(code: 0, message: message) }
            catch IPCError.invalidResponse {
                throw CoreError.invalidState("Patch nhận được không khớp mã băm Core gửi. Không lưu")
            }
        }
        guard let manifest, String(manifest.id) == runID, projection.accepted else {
            throw CoreError.invalidState("Chưa có ứng viên đã chấp nhận còn hợp lệ")
        }
        do { return try await client.patch(manifest) }
        catch IPCError.remote(_, let message) { invalidateCandidate(message); throw IPCError.remote(code: 0, message: message) }
    }

    public func exportPatch(runID: String, to url: URL) async throws {
        guard url.isFileURL, url.pathExtension == "patch" else { throw IPCError.invalidRequest }
        let patch = try await acceptedPatch(runID: runID)
        try Data(patch.utf8).write(to: url, options: .atomic)
    }

    public func updatePermissions(presetID: String, changes: [PermissionChange]) async throws {
        throw CoreError.invalidState("Quyền của run đã khóa. Sửa preset trong Cài đặt › Đội; thay đổi chỉ áp dụng cho run mới")
    }
}

extension RunFacts {
    public static func active(_ status: String) -> Bool { ["running", "paused", "cancelling"].contains(status) }
}
