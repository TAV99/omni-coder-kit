import Foundation

/// One coherent window state per Rust snapshot. Only the activity delta is appended.
public struct DesktopState: Codable, Equatable, Sendable {
    public let run: Run
    public let tasks: [SquadTask]
    public let reviews: [Review]
    public let status: String
    public let reviewer: String?
    public let gate: CoreIPC.Gate?
    public let turns: [CoreIPC.Turn]
    public let testReport: String?
    public let textResult: String?
    public let candidateDigest: String?
    public let problem: String?
    public let chatOpen: Bool
    /// Job facts the stage line groups away: raw phase, explicit mode, suite and parent.
    public let facts: RunFacts
    /// The plan on the latest plan gate, with its changes since the previous version.
    public let plan: PlanProposal?
    /// The plan version the person approved, from Core's own record. Reading or cancelling a plan is not approval.
    public var approvedPlan: Int?
    public let graph: GraphSummary?
    public let recovery: [RecoveryStep]
    public let lead: [LeadExchange]
    /// Every structured review in order. The last one is current; earlier ones are history.
    public let assessments: [ReviewNotes]
    public let validation: Validation
    public let telemetry: [TurnRecord]
    /// The single reviewed candidate, present only while Core can replay it.
    public let candidate: CandidateView?
    /// The whole candidate was rejected. Nothing can be exported.
    public let candidateRejected: Bool
    /// The CLI currently serving the Lead and reviewer (P1). Nil from an older Core.
    public var roles: CoreIPC.Roles? = nil
    /// Skills resolved before any model call, per agent (P2). Preparation only, not proof of use.
    public var skillManifest: [String: [String: String]]? = nil
    /// Core's export state for the reviewed candidate (P2). Nil when Core cannot tell.
    public var ship: CoreIPC.Ship? = nil
    /// Local Git readiness (P3). A snapshot of the checkout when it was read, never a permission.
    public var git: CoreIPC.GitStatus? = nil
    /// Why Git readiness could not be read, in Core's words.
    public var gitProblem: String? = nil
    /// Offline PR and release copy for the selected candidate (P3). Untrusted text.
    public var draft: CoreIPC.ShipDraft? = nil
    /// Local receipts of terminal GitHub sends (P4). Historical evidence, never live remote state.
    public var github: CoreIPC.GitHubStatus? = nil
    /// Cached GitHub observations (P5). Each slot keeps its own time; a failed latest attempt makes it old.
    public var tracking: CoreIPC.GitHubTracking? = nil
    /// The run's AI Lead thread (P7), merged across pages. Nil on older Cores and non-interactive runs.
    public var conversation: ChatThread? = nil
    /// Private clarification history (P8). Forms open only for the matching live gate.
    public var questions: CoreIPC.QuestionHistory? = nil
    /// An answer submission whose receipt is unknown, for the displayed run only.
    public var pendingAnswer: PendingAnswer? = nil
    /// P12 adapters and request summaries for a run that opted in to local tools.
    public var tools: CoreIPC.ToolsView? = nil
    /// The private preview of the live tool gate only. Kept out of activity and exports.
    public var toolPreview: CoreIPC.ToolRequest? = nil
    /// Timeline position of each tool request, to place it in the Lead thread.
    public var toolSeqs: [String: Int64] = [:]
    /// A tool decision whose receipt is unknown, for the displayed run only.
    public var pendingTool: PendingToolDecision? = nil
    /// Core offers all three P12 methods.
    public var canUseLocalTools = false
    /// P13 structural requests of this run, in timeline order.
    public var replans: [CoreIPC.ReplanView] = []
    /// Timeline position of each request, and who asked ("Human" or the Lead side).
    public var replanSeqs: [String: Int64] = [:]
    public var replanAuthors: [String: String] = [:]
    /// Structural commands whose receipt is unknown, for the displayed run only.
    public var pendingReplanProposal: PendingReplanCommand? = nil
    public var pendingReplanDecision: PendingReplanCommand? = nil
    /// Core offers all three P13 methods, and whether a request may be submitted now.
    public var canUseStructuralReplans = false
    public var canProposeReplan = false
    /// The displayed run opted in to structural replanning.
    public var structuralReplans = false
    /// P14: the latest Lead context budget and the run's frozen note selection.
    public var contextBudget: CoreIPC.ContextBudget? = nil
    public var leadNotes: [CoreIPC.NoteRef] = []
    /// Core offers all four P14 methods.
    public var canUseMemory = false
    /// D/E/F: the policy bound to the run, and which reads Core offers.
    public var executionPolicy: CoreIPC.ExecutionPolicy? = nil
    /// Core's terminal cause for the run, when it has a known one.
    public var runErrorCode: String? = nil
    public var canReadExecutionReport = false
    public var canReadTaskWorkspaces = false
    /// Core lets the person choose the task for a finding that names none.
    public var canAssignFindings = false
    /// Why the connected Core cannot take this run's policy again unchanged. Empty when it can.
    public var retryPolicyIssues: [String] = []
    /// W7 receipts from `task_completed` and `proposal` events, in event order. Bodies stay in Core.
    public var artifactReceipts: [ArtifactReceiptRow] = []
    /// Observed waves by completion sequence. A later replan can change the graph's order.
    public var completionWaves: [Int64: Int]? = nil
    /// Lead P4: live pending worker questions from `v1.snapshot`, private dialogue history from
    /// `v1.worker_dialogue`, and per-request uncertain answer receipts.
    public var workerQuestions: [CoreIPC.WorkerQuestionGroup] = []
    public var workerDialogue: [CoreIPC.WorkerDialogueItem] = []
    public var pendingWorkerAnswers: [String: CoreIPC.WorkerAnswerOutstanding] = [:]
    public var canUseWorkerQuestions = false
    public var workerQuestionsEnabled = false

    /// Only a pending, unpaused, non-stopping turn of a running job can accept input.
    public func canAnswerWorkerQuestion(_ group: CoreIPC.WorkerQuestionGroup) -> Bool {
        guard canUseWorkerQuestions, status == "running",
              workerQuestions.contains(where: {
                  $0.taskId == group.taskId && $0.turnId == group.turnId && $0.requestId == group.requestId
              }) else {
            return false
        }
        guard let turn = turns.first(where: { $0.taskId == group.taskId && Int64($0.turnId) == group.turnId }) else { return false }
        return !turn.paused && !turn.stopping
    }
    /// An explicit retry resubmits the reviewed policy, so the connected Core must still offer it.
    /// True for a run without a policy, which is retried without one.
    public var retryKeepsPolicy: Bool {
        guard let policy = executionPolicy else { return true }
        return retryPolicyIssues.isEmpty && canReadExecutionReport && (!policy.usesWorktrees || canReadTaskWorkspaces)
    }

    /// The run ended on a refusal of its own reviewed policy. The same request would be refused again.
    public var endedOnPolicyRefusal: Bool { runErrorCode.map(WorkerText.policyRefusals.contains) ?? false }
    /// Subagent cards (P9). History only; controls still come from the live snapshot.
    public var agents: AgentDeck? = nil
    /// Session recovery facts for an interrupted run (P6).
    public var sessionRecovery: CoreIPC.RecoveryStatus? = nil
    /// A lost recovery reply. The saved key is reused on the next try.
    public var recoveryProblem: String? = nil
    /// P10: unstarted task IDs that may be steered now, and whether a request is pending. Advisory.
    /// P11 quota policy, observations and waits. `active` is execution state, not the configured value.
    public var quota: CoreIPC.QuotaView? = nil
    /// A policy change whose receipt is unknown.
    public var pendingQuota: PendingQuotaPolicy? = nil
    /// Core offers `v1.set_quota_policy`.
    public var canSetQuotaPolicy = false
    public var steeringTasks: [String] = []
    public var steeringBusy: Bool = false
    /// Transient Lead reply text for unanswered questions. Never history.
    public var previews: PreviewBook? = nil
    /// A steering request whose receipt is unknown.
    public var pendingSteer: PendingSteer? = nil
    /// A steering decision whose receipt is unknown, for the open proposal only.
    public var steeringDecisionProblem: String? = nil
    /// The latest steering step Core recorded.
    public var steerOutcome: SteerOutcome? = nil

    public var assessment: ReviewNotes? { assessments.last }

    /// Findings on the open correction gate for one task.
    public func correctableFindings(for taskID: String) -> [CoreIPC.Issue] {
        gate?.correctable(for: taskID, tasks: Set(graph?.nodes.map(\.id) ?? []), canAssign: canAssignFindings) ?? []
    }
}

/// One private artifact receipt: which event produced it, never the artifact itself.
public struct ArtifactReceiptRow: Codable, Equatable, Sendable, Identifiable {
    public let seq: Int64
    public let kind, agent: String
    public let taskID: String?
    public let receipt: CoreIPC.ArtifactReceipt
    public var id: Int64 { seq }
}

struct Projection: Sendable {
    var plan: CoreIPC.Gate?
    var receipts: [ArtifactReceiptRow] = []
    var startedWaves: [String: Int] = [:]
    var completionWaves: [Int64: Int] = [:]
    var approvedPlan: Int?
    var plans: [Int: [CoreIPC.Assignment]] = [:]
    var assessment: CoreIPC.Assessment?
    var assessments: [ReviewNotes] = []
    var corrections = 0
    var accepted = false
    var rejected = false
    var passedReport: String?
    var workerStates: [String: TaskState] = [:]
    var assignments: [CoreIPC.Assignment] = []
    var workspaceAttempt = 0
    var validation = Validation()
    var recovery: [RecoveryStep] = []
    var lead: [LeadExchange] = []
    var turns: [TurnRecord] = []
    var merges: [String: String] = [:]

    /// Diagnostics are untrusted and can be large; keep a bounded excerpt for the panel only.
    static func excerpt(_ text: String) -> String {
        text.count > 4000 ? String(text.prefix(4000)) + "\n…" : text
    }

    mutating func consume(_ events: [CoreIPC.Event], run: CoreIPC.Run) throws -> [LogEntry] {
        try events.map { event in
            var entry = event.activity(in: run)
            let bytes = Data(event.message.utf8)
            let decoder = RPC.decoder()
            if event.agent == "Human" { entry.actor = .you }
            func step(_ kind: RecoveryStep.Kind, _ tasks: [String] = [], worker: String? = nil, reason: String? = nil,
                      revision: Int? = nil, retries: Int? = nil, attempt: Int? = nil) {
                recovery.append(RecoveryStep(id: event.seq, at: event.at, kind: kind, taskIDs: tasks, worker: worker,
                                             reason: reason, revision: revision, retriesRemaining: retries, attempt: attempt))
            }
            struct TaskRef: Decodable { let taskId: String? }
            if let receipt = event.artifactReceipt {
                receipts.append(ArtifactReceiptRow(seq: event.seq, kind: event.kind, agent: event.agent,
                                                   taskID: event.kind == "task_completed" ? event.taskID : nil, receipt: receipt))
            }
            switch event.kind {
            case "awaiting_input":
                let gate = try decoder.decode(CoreIPC.Gate.self, from: bytes)
                if gate.kind == "plan" {
                    plan = gate
                    plans[gate.version] = gate.tasks ?? []
                    entry.actor = .lead
                    entry.kind = .plan
                    entry.text = "Kế hoạch v\(gate.version)"
                }
            case "lead_message":
                struct Message: Decodable { let messageId: Int?; let text: String }
                let message = try decoder.decode(Message.self, from: bytes)
                entry.kind = .note
                entry.text = message.text
                if let id = message.messageId { lead.append(LeadExchange(id: id, question: message.text, state: .queued)) }
            case "lead_delivered":
                struct Delivery: Decodable { let messageId: Int }
                if let delivery = try? decoder.decode(Delivery.self, from: bytes),
                   let index = lead.firstIndex(where: { $0.id == delivery.messageId }) {
                    lead[index].state = .delivered
                    entry.text = "Lead đã nhận câu hỏi #\(delivery.messageId)"
                }
                entry.kind = .note
            case "lead_answer", "lead_answer_failed":
                struct Answer: Decodable { let messageId: Int?; let text: String }
                let answer = try decoder.decode(Answer.self, from: bytes)
                entry.kind = .note
                entry.text = answer.text
                if let id = answer.messageId, let index = lead.firstIndex(where: { $0.id == id }) {
                    lead[index].state = event.kind == "lead_answer" ? .answered : .failed
                    lead[index].answer = answer.text
                }
            case "turn_finished":
                struct Finished: Decodable {
                    let id: String
                    let provider: Runtime?
                    let model: String?
                    let inputFiles, skills: [String]?
                    let elapsedMs: Int?
                }
                if let turn = try? decoder.decode(Finished.self, from: bytes) {
                    turns.append(TurnRecord(id: event.seq, taskID: turn.id, executor: event.agent, provider: turn.provider,
                                            model: turn.model?.isEmpty == false ? turn.model : nil,
                                            inputFiles: turn.inputFiles ?? [], skills: turn.skills ?? [], elapsedMs: turn.elapsedMs ?? 0))
                    entry.text = "turn_finished · \(turn.id)"
                }
            case "task_failed":
                step(.failed, [event.taskID].compactMap(\.self), reason: event.failureReason)
            case "replan_requested" where (try? JSONSerialization.jsonObject(with: bytes) as? [String: Any])?["request_id"] != nil:
                // P13 structural requests are shown in the Lead thread, not as provider recovery.
                break
            case "replan_requested":
                struct Replan: Decodable { let revision: Int?; let retriesRemaining: Int? }
                let replan = try? decoder.decode(Replan.self, from: bytes)
                let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any]
                let failed = (object?["failed"] as? [String]) ?? ((object?["failed"] as? [String: Any]).map { Array($0.keys).sorted() } ?? [])
                step(.replan, failed, revision: replan?.revision, retries: replan?.retriesRemaining)
            case "graph_revised":
                if let revision = event.revision {
                    step(.revised, revision.changes.map(\.id),
                         reason: revision.changes.map { "\($0.id) → \($0.worker)" }.joined(separator: " · "),
                         revision: revision.revision, retries: revision.retriesRemaining)
                }
            case "recovery_selected":
                struct Selection: Decodable { let taskId: String?; let worker: String? }
                let selection = try? decoder.decode(Selection.self, from: bytes)
                step(.selected, [selection?.taskId].compactMap(\.self), worker: selection?.worker)
                entry.kind = .approval
            case "plan_restored":
                step(.restored)
            case "task_reused":
                step(.reused, [event.taskID].compactMap(\.self))
            case "task_started":
                struct Start: Decodable { let id: String; let wave: Int? }
                if let start = try? decoder.decode(Start.self, from: bytes) {
                    startedWaves[start.id] = start.wave
                }
            case "task_completed":
                if let id = event.taskID { completionWaves[event.seq] = startedWaves.removeValue(forKey: id) }
            case "workspace_opened":
                startedWaves.removeAll()
                struct Opened: Decodable { let attempt: Int; let restored: [String: Restored]?; struct Restored: Decodable { let executor: String? } }
                if let opened = try? decoder.decode(Opened.self, from: bytes) {
                    workspaceAttempt = opened.attempt
                    // A fresh attempt invalidates the previous attempt's build and test evidence.
                    validation.build = .pending
                    validation.tests = .pending
                    validation.buildDigest = nil
                    validation.testedDigest = nil
                    validation.report = nil
                    validation.diagnostic = nil
                    let restored = (opened.restored ?? [:]).keys.sorted()
                    if opened.attempt > 1 || !restored.isEmpty { step(.workspace, restored, attempt: opened.attempt) }
                }
            case "correction_plan":
                struct Redo: Decodable { let redo: [String] }
                step(.correction, (try? decoder.decode(Redo.self, from: bytes))?.redo ?? [])
            case "stop_turn", "cancel_task", "pause_task", "resume_task":
                let kind: RecoveryStep.Kind = switch event.kind {
                case "stop_turn": .stopped
                case "cancel_task": .cancelled
                case "pause_task": .held
                default: .released
                }
                step(kind, [(try? decoder.decode(TaskRef.self, from: bytes))?.taskId].compactMap(\.self))
                entry.kind = .approval
            case "file_merged":
                struct Merged: Decodable { let path: String; let method: String }
                if let merged = try? decoder.decode(Merged.self, from: bytes) { merges[merged.path] = merged.method }
            case "candidate_accepted":
                accepted = true
                entry.kind = .approval
            case "candidate_rejected":
                rejected = true
                entry.kind = .approval
            case "plan_approved":
                approvedPlan = plan?.version
                entry.kind = .approval
            case "plan_change_requested":
                entry.kind = .approval
            case "build_passed":
                validation.build = .passed
                validation.buildDigest = event.message.trimmingCharacters(in: .whitespacesAndNewlines)
            case "build_failed":
                validation.build = .failed
                validation.tests = .skipped
                validation.diagnostic = Self.excerpt(event.message)
                passedReport = nil
            case "tests_passed":
                let evidence = event.testEvidence
                validation.tests = .passed
                validation.testedDigest = evidence?.digest
                validation.report = evidence?.report
                validation.diagnostic = nil
                passedReport = evidence?.report
            case "tests_failed":
                validation.tests = .failed
                validation.diagnostic = Self.excerpt(event.message)
                passedReport = nil
            case "needs_fix":
                passedReport = nil
            case "structured_review":
                let review = try decoder.decode(CoreIPC.Assessment.self, from: bytes)
                assessment = review
                assessments.append(ReviewNotes(verdict: review.verdict, notes: review.notes, findings: review.findings.map {
                    ReviewFinding(id: $0.id, taskID: $0.taskId, title: $0.title, suggestion: $0.suggestion,
                                  severity: $0.severity == "must_fix" ? .mustFix : .suggestion, path: $0.path, line: $0.line)
                }, attempt: workspaceAttempt))
                validation.revalidating = false
            case "correction_requested":
                corrections += 1
                // Corrections invalidate earlier evidence until build, test and review return.
                validation.revalidating = true
                validation.build = .pending
                validation.tests = .pending
                validation.testedDigest = nil
                validation.buildDigest = nil
                validation.report = nil
                validation.diagnostic = nil
                // A profile's own correction is Core's step, not the person's decision.
                if event.agent != "Core" { entry.kind = .approval }
            case "assignment":
                assignments.append(.init(id: event.agent, task: event.message, worker: event.agent, dependsOn: [], writes: []))
            case "stage_started":
                if event.phase == "build" { validation.build = .running }
                if event.phase == "test" {
                    if validation.build == .pending { validation.build = .skipped }
                    validation.tests = .running
                }
                if ["cook", "fix"].contains(event.phase) { workerStates[event.agent] = .running(step: event.phase) }
            case "proposal": workerStates[event.agent] = .proposed
            default: break
            }
            return entry
        }
    }

    private func proposal(_ gate: CoreIPC.Gate) -> PlanProposal {
        let tasks = gate.tasks ?? []
        guard let previous = plans[gate.version - 1] else {
            var plan = PlanProposal(version: gate.version, reviewer: gate.reviewer, tasks: tasks, added: [], removed: [], changed: [],
                                    previousVersion: nil, toolResults: gate.toolResults ?? [])
            plan.executionPolicy = gate.executionPolicy
            plan.plannedWaves = gate.waves?.sorted { $0.wave < $1.wave }.map(\.tasks)
            return plan
        }
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let new = Set(tasks.map(\.id))
        var plan = PlanProposal(version: gate.version, reviewer: gate.reviewer, tasks: tasks,
                                added: tasks.map(\.id).filter { old[$0] == nil },
                                removed: previous.map(\.id).filter { !new.contains($0) },
                                changed: tasks.filter { task in old[task.id].map { $0 != task } ?? false }.map(\.id),
                                previousVersion: gate.version - 1, toolResults: gate.toolResults ?? [])
        plan.executionPolicy = gate.executionPolicy
        plan.plannedWaves = gate.waves?.sorted { $0.wave < $1.wave }.map(\.tasks)
        return plan
    }

    func render(_ snapshot: CoreIPC.Snapshot, manifest: CoreIPC.Manifest?, files: [FileChange],
                evidence: CoreIPC.TestEvidence?, problem: String?) -> DesktopState {
        let job = snapshot.run
        let gate = snapshot.gate
        let nodes = snapshot.graph?.tasks ?? []
        let stage: Stage
        if gate?.kind == "plan" { stage = .plan }
        else if job.status == "awaiting_human", job.test == nil { stage = .accept }
        else if manifest != nil { stage = accepted ? .ship : .accept }
        else if job.status == "integrated" { stage = .ship }
        else if job.status == "rejected" || rejected { stage = .accept }
        else if job.phase == "plan" { stage = .skill }
        else if ["build", "test", "accept"].contains(job.phase) { stage = .check }
        else { stage = Stage(rawValue: job.phase) ?? .think }

        let items = nodes.isEmpty ? (plan?.tasks ?? assignments) : nodes.map {
            CoreIPC.Assignment(id: $0.id, task: $0.task, worker: $0.worker, dependsOn: $0.dependsOn, writes: $0.writes)
        }
        var reviews: [Review] = []
        var tasks: [SquadTask] = []
        for item in items {
            let node = nodes.first { $0.id == item.id }
            let executor = node?.executor ?? item.worker
            guard let owner = job.team.first(where: { $0.name == item.worker }),
                  let agent = job.team.first(where: { $0.name == executor }) else { continue }
            let read = ([owner.scope ?? ""] + (owner.editFiles ?? [])).filter { !$0.isEmpty }
            var state = workerStates[item.worker] ?? .waiting
            if let node {
                state = switch node.status {
                case "running": .running(step: job.phase)
                case "completed": .proposed
                default: .waiting
                }
            }
            if let assessment {
                let findings = assessment.findings.filter { $0.taskId == item.id }.map {
                    Finding(id: $0.id, severity: $0.severity == "must_fix" ? .mustFix : .suggestion,
                            title: $0.title, path: $0.path, line: $0.line, suggestion: $0.suggestion)
                }
                reviews.append(Review(taskID: item.id, verdict: assessment.verdict == "APPROVE" ? .pass : .fail,
                                      findings: findings, correctionAttempt: corrections))
                if gate?.kind == "correction", !findings.isEmpty { state = .reviewFailed }
            }
            if gate?.kind == "recovery", gate?.taskId == item.id { state = .interrupted(reason: gate?.reason ?? "recovery") }
            if job.status == "cancelled" { state = .cancelled }
            if job.status == "rejected" || rejected { state = .rejected }
            if job.status == "integrated" { state = .accepted }
            if ["failed", "interrupted"].contains(job.status), state != .proposed {
                state = .interrupted(reason: job.status == "interrupted" ? RunStore.restartReason : job.error ?? "failed")
            }
            if job.status == "awaiting_human", job.test == nil { state = .proposed }
            // The candidate is run-level. Tasks never host its files.
            if manifest != nil { state = accepted ? .accepted : .proposed }
            let scope = Scope(read: read, propose: item.writes, denied: [])
            tasks.append(SquadTask(id: item.id, title: item.task, role: executor, runtime: agent.provider,
                                   model: agent.model?.isEmpty == false ? agent.model! : "model mặc định",
                                   attempt: node?.taskAttempt ?? (state == .waiting ? 0 : 1),
                                   state: state, scope: scope, filesRead: [], draft: nil))
        }

        let graph = snapshot.graph.map { graph in
            let statuses = Dictionary(graph.tasks.map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
            return GraphSummary(
                attempt: graph.attempt, revision: graph.revision, retriesRemaining: graph.retriesRemaining,
                exhausted: graph.exhaustedProviders ?? [],
                nodes: graph.tasks.map {
                    var node = GraphNodeView(id: $0.id, task: $0.task, owner: $0.worker, executor: $0.executor, status: $0.status,
                                             wave: $0.wave, attempt: $0.taskAttempt, reused: $0.reused, dependsOn: $0.dependsOn,
                                             writes: $0.writes, reason: $0.reason,
                                             blockedBy: $0.blockedBy ?? $0.dependsOn.filter { statuses[$0] != "completed" })
                    node.criticalDepth = $0.criticalDepth
                    return node
                },
                shared: graph.sharedFiles.values.sorted { $0.path < $1.path }.map {
                    SharedPath(path: $0.path, first: $0.first, second: $0.second, status: $0.status, method: $0.method ?? merges[$0.path])
                },
                workspaceDigest: graph.workspaceDigest, order: graph.waves?.sorted { $0.wave < $1.wave }.map(\.tasks),
                graphVersion: graph.graphVersion, executionPolicy: graph.executionPolicy)
        }

        func owners(_ path: String) -> [String] {
            var names: [String] = []
            for item in items where item.writes.contains(path) && !names.contains(item.worker) { names.append(item.worker) }
            return names
        }
        let candidate = manifest.map { manifest in
            CandidateView(reviewedDigest: manifest.digest, testedDigest: evidence?.digest, test: evidence?.test ?? job.test,
                          files: manifest.files.map { file in
                              let change = files.first { $0.path == file.path }
                              return CandidateFile(path: file.path, created: file.created, added: change?.added ?? 0,
                                                   removed: change?.removed ?? 0, diff: change?.diff ?? "",
                                                   owners: owners(file.path), method: merges[file.path])
                          },
                          decision: rejected ? .rejected : accepted ? .accepted : .pending)
        }

        var validation = validation
        validation.test = job.rehearsal ? nil : job.test
        // A profile adds one round of the person's own after Core's two.
        validation.correctionLimit = job.executionPolicy?.autonomy?.corrects == true ? 3 : job.test == nil ? 1 : 2
        if gate?.kind == "correction" { validation.correctionsUsed = max(0, gate!.version - 1) }
        if job.test == nil || job.rehearsal {
            validation.build = .skipped
            validation.tests = .skipped
        }
        if let evidence, validation.testedDigest == nil {
            validation.testedDigest = evidence.digest
            validation.report = evidence.report
            validation.tests = .passed
        }

        let terminal = !["running", "paused", "cancelling"].contains(job.status)
        let lead = lead.map { exchange in
            var exchange = exchange
            if terminal, exchange.state == .queued || exchange.state == .delivered { exchange.state = .undelivered }
            return exchange
        }
        let facts = RunFacts(key: job.key, project: job.project, status: job.status, phase: job.phase, mode: job.mode.desktop,
                             test: job.test, parent: job.parent, finished: job.finished,
                             manualRecovery: job.manualRecovery == true, team: job.team)
        let run = Run(id: String(job.id), projectID: job.project, goal: job.goal,
                      mode: job.rehearsal ? .rehearsal : .real, stage: stage, planVersion: plan?.version ?? 1,
                      startedAt: job.started, taskIDs: tasks.map(\.id))
        var state = DesktopState(run: run, tasks: tasks, reviews: reviews, status: job.status, reviewer: job.reviewer?.name,
                            gate: gate, turns: snapshot.turns ?? [],
                            testReport: evidence?.report ?? (job.status == "integrated" ? passedReport : nil),
                            textResult: job.test == nil ? job.output : nil, candidateDigest: manifest?.digest,
                            problem: problem ?? ExecutionText.failure(job.errorCode) ?? job.error, chatOpen: snapshot.chatOpen == true,
                            facts: facts, plan: plan.map(proposal), graph: graph, recovery: recovery, lead: lead,
                            assessments: assessments, validation: validation, telemetry: turns, candidate: candidate,
                            candidateRejected: rejected || job.status == "rejected", completionWaves: completionWaves)
        state.approvedPlan = approvedPlan
        return state
    }
}
