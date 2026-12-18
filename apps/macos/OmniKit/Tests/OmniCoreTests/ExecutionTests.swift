import Foundation
import Testing
@testable import OmniCore

/// D/E/F wire contract (native/LEAD-EXECUTION.md, native/LEAD-WORKTREES.md), offline.
@Suite struct ExecutionTests {
    private let decoder = RPC.decoder()

    private func json(_ value: some Encodable) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONSerialization.jsonObject(with: encoder.encode(value)) as! [String: Any]
    }

    private func health(_ methods: String) throws -> CoreIPC.Health {
        try decoder.decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":[\#(methods)]}"#.utf8))
    }

    private static let team = RunDraftTests.base

    private func draft() -> RunDraft {
        RunDraft(goal: "Fix", preset: "T", team: Self.team, mode: .coordinate, test: "test.js")
    }

    private var project: URL { FileManager.default.temporaryDirectory }

    @Test func capabilitiesNeedEveryMethod() throws {
        #expect(!RustCoreClient.supportsExecutionPolicy(try health(#""v1.graph""#)))
        #expect(RustCoreClient.supportsExecutionPolicy(try health(#""v1.execution_report""#)))
        #expect(!RustCoreClient.supportsTaskWorktrees(try health(#""v1.execution_report","v1.task_workspaces""#)))
        #expect(!RustCoreClient.supportsTaskWorktrees(try health(#""v1.task_workspaces","v1.task_diff""#)))
        #expect(RustCoreClient.supportsTaskWorktrees(try health(#""v1.execution_report","v1.task_workspaces","v1.task_diff""#)))
    }

    @Test func untouchedDraftSendsNoPolicy() throws {
        let job = try draft().job(key: "k", project: project)
        #expect(job.executionPolicy == nil)
        #expect(try json(job)["execution_policy"] == nil)
    }

    @Test func emptyPolicyOptsInAndDefaultsAreDropped() throws {
        var d = draft()
        d.executionPolicy = CoreIPC.ExecutionPolicy()
        #expect((try json(d.job(key: "k", project: project))["execution_policy"] as? [String: Any])?.isEmpty == true)

        d.executionPolicy = CoreIPC.ExecutionPolicy(order: .taskId, maxParallel: 2, providerLimits: [:],
                                                    workerContext: .task, maxWorkerBytes: 65_536, workspace: .snapshot)
        let sent = try json(d.job(key: "k", project: project))["execution_policy"] as! [String: Any]
        #expect(Set(sent.keys) == ["order", "max_parallel", "worker_context", "max_worker_bytes"])
        #expect(sent["order"] as? String == "task_id" && sent["worker_context"] as? String == "task")

        d.executionPolicy = CoreIPC.ExecutionPolicy(providerLimits: ["codex": 2], workspace: .gitWorktree)
        let worktree = try json(d.job(key: "k", project: project))["execution_policy"] as! [String: Any]
        #expect(worktree["workspace"] as? String == "git_worktree")
        #expect(worktree["provider_limits"] as? [String: Int] == ["codex": 2])
    }

    @Test func outOfRangeOrWrongModeNeverSubmits() throws {
        for bad in [CoreIPC.ExecutionPolicy(maxParallel: 5), CoreIPC.ExecutionPolicy(maxWorkerBytes: 1023),
                    CoreIPC.ExecutionPolicy(maxWorkerBytes: 262_145), CoreIPC.ExecutionPolicy(providerLimits: ["codex": 0]),
                    CoreIPC.ExecutionPolicy(providerLimits: ["gpt": 1])] {
            var d = draft()
            d.executionPolicy = bad
            #expect(!d.problems.isEmpty)
            #expect(throws: IPCError.self) { try d.job(key: "k", project: project) }
            #expect(throws: IPCError.self) {
                try CoreIPC.Job(key: "k", project: project, goal: "g", team: Self.team, mode: .coordinate(test: "t.js"),
                                interactive: true, executionPolicy: bad)
            }
        }
        var develop = RunDraft(goal: "Fix", preset: "T", team: Self.team, mode: .develop, test: "test.js")
        develop.executionPolicy = CoreIPC.ExecutionPolicy()
        #expect(develop.problems.contains { $0.contains("Điều phối") })
        #expect(throws: IPCError.self) {
            try CoreIPC.Job(key: "k", project: project, goal: "g", team: Self.team, mode: .develop(test: "t.js"),
                            interactive: true, executionPolicy: CoreIPC.ExecutionPolicy())
        }
        #expect(throws: IPCError.self) {
            try CoreIPC.Job(key: "k", project: project, goal: "g", team: Self.team, mode: .coordinate(test: "t.js"),
                            interactive: false, executionPolicy: CoreIPC.ExecutionPolicy())
        }
    }

    @Test func planGateCarriesPolicyAndCoreWaves() throws {
        let gate = try decoder.decode(CoreIPC.Gate.self, from: Data(#"""
        {"kind":"plan","version":1,"reviewer":"QA",
         "tasks":[{"id":"a","task":"A","worker":"W","depends_on":[],"writes":["a.js"]},
                  {"id":"z","task":"Z","worker":"W","depends_on":[],"writes":["z.js"]},
                  {"id":"tail","task":"T","worker":"W","depends_on":["z"],"writes":["t.js"]}],
         "waves":[{"wave":2,"tasks":["a","tail"]},{"wave":1,"tasks":["z"]}],
         "execution_policy":{"max_parallel":1,"provider_limits":{"claude":1},"order":"critical_path","worker_context":"full"}}
        """#.utf8))
        #expect(gate.executionPolicy?.maxParallel == 1 && gate.executionPolicy?.limit(for: .claude) == 1)
        #expect(gate.executionPolicy?.usesWorktrees == false)
        var plan = PlanProposal(version: 1, reviewer: "QA", tasks: gate.tasks ?? [], added: [], removed: [], changed: [], previousVersion: nil)
        // Dependency levels put a and z together.
        #expect(plan.waves.map { $0.map(\.id) } == [["a", "z"], ["tail"]])
        plan.plannedWaves = gate.waves?.sorted { $0.wave < $1.wave }.map(\.tasks)
        #expect(plan.waves.map { $0.map(\.id) } == [["z"], ["a", "tail"]])

        let legacy = try decoder.decode(CoreIPC.Gate.self, from: Data(#"{"kind":"plan","version":1,"tasks":[]}"#.utf8))
        #expect(legacy.executionPolicy == nil && legacy.waves == nil)
    }

    @Test func graphAndRunCarryPolicyDepthAndErrorCode() throws {
        let graph = try decoder.decode(CoreIPC.Graph.self, from: Data(#"""
        {"id":4,"status":"running","attempt":1,"shared_files":{},
         "execution_policy":{"max_parallel":2,"provider_limits":{},"order":"task_id","worker_context":"task","workspace":"git_worktree","max_worker_bytes":4096},
         "tasks":[{"id":"z","worker":"W","task":"Z","writes":[],"depends_on":[],"wave":1,"status":"queued","critical_depth":2}]}
        """#.utf8))
        #expect(graph.executionPolicy?.usesWorktrees == true && graph.executionPolicy?.effectiveContext == .task)
        #expect(graph.tasks.first?.criticalDepth == 2)
        let old = try decoder.decode(CoreIPC.Graph.self, from: Data(#"{"id":1,"status":"running","attempt":1,"tasks":[{"id":"z","worker":"W","task":"Z","writes":[],"depends_on":[],"wave":1,"status":"queued"}],"shared_files":{}}"#.utf8))
        #expect(old.executionPolicy == nil && old.tasks.first?.criticalDepth == nil)

        #expect(ExecutionText.failure("worker_context_limit")?.contains("không phải lỗi hạn mức") == true)
        #expect(ExecutionText.failure("workspace_failed")?.contains("Git") == true)
        #expect(ExecutionText.failure("quota_exhausted") == nil && ExecutionText.failure(nil) == nil)
        #expect(ExecutionText.reason("worker_context_limit") != nil && ExecutionText.reason("quota") == nil)
    }

    @Test func reportKeepsTaskIDsAndCoreArithmetic() throws {
        let report = try decoder.decode(CoreIPC.ExecutionReport.self, from: Data(#"""
        {"id":7,"enabled":true,"execution_policy":{"max_parallel":4,"provider_limits":{},"order":"critical_path","worker_context":"task"},
         "estimator":"utf8_bytes_div_4_ceiling",
         "totals":{"calls":2,"errors":1,"blocked":1,"input_bytes":10,"serialized_bytes":12,"output_bytes":5,"estimated_input_tokens":4,"estimated_output_tokens":2,"removed_context_bytes":7},
         "by_role":{"worker":{"calls":2,"errors":1,"blocked":1,"input_bytes":10,"serialized_bytes":12,"output_bytes":5,"estimated_input_tokens":4,"estimated_output_tokens":2,"removed_context_bytes":7}},
         "by_provider":{"codex":{"calls":2,"errors":1,"blocked":1,"input_bytes":10,"serialized_bytes":12,"output_bytes":5,"estimated_input_tokens":4,"estimated_output_tokens":2,"removed_context_bytes":7}},
         "by_task":{"api_route":{"calls":2,"errors":1,"blocked":1,"input_bytes":10,"serialized_bytes":12,"output_bytes":5,"estimated_input_tokens":4,"estimated_output_tokens":2,"removed_context_bytes":7}},
         "reused_tasks":1,
         "attempts":[
          {"seq":3,"phase":"cook","agent":"W","role":"worker","provider":"codex","model":"","task_id":"api_route","turn_id":1,"status":"response","input_bytes":5,"serialized_bytes":6,"output_bytes":5,"removed_context_bytes":7},
          {"seq":4,"phase":"cook","agent":"W","role":"worker","provider":"codex","model":"","task_id":"api_route","turn_id":2,"status":"error","input_bytes":5,"serialized_bytes":6,"output_bytes":null,"removed_context_bytes":0},
          {"seq":5,"phase":"cook","agent":"W","role":"worker","provider":"codex","model":"","task_id":"api_route","turn_id":3,"status":"blocked","input_bytes":900,"serialized_bytes":901,"output_bytes":null,"removed_context_bytes":0},
          {"seq":6,"phase":"plan","agent":"Lead","role":"lead","provider":"claude","model":"","task_id":null,"turn_id":null,"status":"response","input_bytes":1,"serialized_bytes":1,"output_bytes":1,"removed_context_bytes":0}]}
        """#.utf8))
        #expect(report.enabled && report.reusedTasks == 1 && report.byProvider["codex"]?.calls == 2)
        // The task ID keeps its underscore: the app sums attempts rather than trusting rewritten keys.
        #expect(report.byTask.map(\.task) == ["api_route"])
        #expect(report.byTask.first?.totals == report.totals)

        let off = try decoder.decode(CoreIPC.ExecutionReport.self, from: Data(#"""
        {"id":7,"enabled":false,"execution_policy":null,"estimator":"utf8_bytes_div_4_ceiling",
         "totals":{"calls":0,"errors":0,"blocked":0,"input_bytes":0,"serialized_bytes":0,"output_bytes":0,"estimated_input_tokens":0,"estimated_output_tokens":0,"removed_context_bytes":0},
         "by_role":{},"by_provider":{},"by_task":{},"reused_tasks":0,"attempts":[]}
        """#.utf8))
        #expect(!off.enabled && off.executionPolicy == nil && off.byTask.isEmpty)
    }

    @Test func workspacesCarryStatisticsOnly() throws {
        let view = try decoder.decode(CoreIPC.TaskWorkspaces.self, from: Data(#"""
        {"id":9,"enabled":true,"items":[{"seq":12,"phase":"cook","task_id":"api_route","executor":"W","reused":false,
          "base_tree":"b","result_tree":"r","files":[
           {"path":"src/new.js","kind":"created","before":"absent","after":"h1","additions":3,"deletions":0},
           {"path":"src/a.js","kind":"modified","before":"h0","after":"h2","additions":1,"deletions":1},
           {"path":"src/b.js","kind":"unchanged","before":"h3","after":"h3","additions":0,"deletions":0}]}]}
        """#.utf8))
        #expect(view.items.first?.taskId == "api_route")
        #expect(view.items.first?.files.map(\.kind) == [.created, .modified, .unchanged])
        #expect(view.items.first?.files.first?.before == "absent")
        let snapshot = try decoder.decode(CoreIPC.TaskWorkspaces.self, from: Data(#"{"id":9,"enabled":false,"items":[]}"#.utf8))
        #expect(!snapshot.enabled && snapshot.items.isEmpty)
        let diff = try decoder.decode(CoreIPC.TaskDiff.self, from: Data(#"{"id":9,"seq":12,"task_id":"api_route","path":"src/a.js","diff":"--- a\n+++ b\n"}"#.utf8))
        #expect(diff.taskId == "api_route" && diff.diff.hasPrefix("---"))
    }

    /// A stopped run as Core records it, with every opt-in the desktop may or may not carry on retry.
    private func stoppedRun(policy: String?) throws -> CoreIPC.Run {
        let field = policy.map { #","execution_policy":\#($0)"# } ?? ""
        let json = #"{"id":7,"key":"k","project":"\#(project.path)","goal":"Goal","status":"failed","phase":"cook","started":1800000000,"test":"test.js","team":\#(DesktopProjectionTests.team),"rehearsal":false,"coordinated":true,"interactive":true,"manual_recovery":true,"interactive_questions":true,"local_tools":true,"structural_replans":true,"lead_notes":[{"id":3,"version":2,"digest":"d"}],"error_code":"worker_context_limit"\#(field)}"#
        return try decoder.decode(CoreIPC.Run.self, from: Data(json.utf8))
    }

    private static let reviewed = #"{"order":"critical_path","max_parallel":2,"provider_limits":{"claude":2},"worker_context":"task","max_worker_bytes":1024,"workspace":"git_worktree"}"#

    @Test func retryResubmitsTheReviewedPolicyAndNothingNewlyGranted() throws {
        let run = try stoppedRun(policy: Self.reviewed)
        let job = try RustSession.retryJob(for: run, key: "child", shareHandoff: true, questions: true, policy: true, worktrees: true)
        #expect(job.parent == 7 && job.key == "child" && job.shareHandoff && job.goal == "Goal" && job.team == run.team)
        // The same limits, order, context and workspace: no limit rises because the run stopped on one.
        #expect(job.executionPolicy == run.executionPolicy && job.executionPolicy?.maxWorkerBytes == 1024)
        #expect(job.manualRecovery == true && job.interactiveQuestions == true)
        // Opt-ins that need a fresh review are never carried by a retry.
        #expect(job.localTools == nil && job.structuralReplans == nil && job.leadNotes == nil)
        let wire = try json(job)
        #expect((wire["execution_policy"] as? [String: Any])?["max_worker_bytes"] as? Int == 1024)
        #expect(wire["parent"] as? Int == 7)
    }

    @Test func retryRefusesBeforeSendingWhatCoreCannotHonor() throws {
        let run = try stoppedRun(policy: Self.reviewed)
        #expect(throws: IPCError.unsupported("v1.execution_report")) {
            try RustSession.retryJob(for: run, key: "k", shareHandoff: false, questions: true, policy: false, worktrees: false)
        }
        #expect(throws: IPCError.unsupported("v1.task_workspaces")) {
            try RustSession.retryJob(for: run, key: "k", shareHandoff: false, questions: true, policy: true, worktrees: false)
        }
        // A policy on the shared snapshot needs no worktree methods.
        let shared = try stoppedRun(policy: #"{"max_parallel":1}"#)
        #expect(try RustSession.retryJob(for: shared, key: "k", shareHandoff: false, questions: true, policy: true, worktrees: false)
            .executionPolicy?.maxParallel == 1)
    }

    @Test func legacyRetryStaysPolicyFree() throws {
        let run = try stoppedRun(policy: nil)
        // Even a Core without D/E/F retries a run that never had a policy, and sends none.
        let job = try RustSession.retryJob(for: run, key: "k", shareHandoff: false, questions: false, policy: false, worktrees: false)
        #expect(job.executionPolicy == nil && job.interactiveQuestions == nil)
        #expect(try json(job)["execution_policy"] == nil)
    }

    @Test func retryControlFollowsTheConnectedCore() throws {
        var state = Projection().render(try DesktopProjectionTests.snapshot(status: "failed", phase: "cook"),
                                        manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.retryKeepsPolicy)
        state.executionPolicy = CoreIPC.ExecutionPolicy(maxParallel: 1)
        #expect(!state.retryKeepsPolicy)
        state.canReadExecutionReport = true
        #expect(state.retryKeepsPolicy)
        state.executionPolicy?.workspace = .gitWorktree
        #expect(!state.retryKeepsPolicy)
        state.canReadTaskWorkspaces = true
        #expect(state.retryKeepsPolicy)
    }

    @Test func stoppedRunSeedsANewDraftWithItsOwnChoices() throws {
        let graph = #"{"id":7,"status":"failed","attempt":1,"tasks":[],"shared_files":{}}"#
        var state = Projection().render(try DesktopProjectionTests.snapshot(status: "failed", phase: "cook", graph: graph),
                                        manifest: nil, files: [], evidence: nil, problem: nil)
        state.executionPolicy = CoreIPC.ExecutionPolicy(order: .criticalPath, maxParallel: 2, providerLimits: [:],
                                                        workerContext: .task, maxWorkerBytes: 1024, workspace: .gitWorktree)
        state.runErrorCode = "worker_context_limit"
        state.structuralReplans = true
        state.leadNotes = [CoreIPC.NoteRef(id: 3, version: 2, digest: "d")]

        let draft = RunDraft(repeating: state)
        #expect(draft.repeatsRun == "7" && draft.goal == "Goal" && draft.mode == .coordinate && draft.test == "test.js")
        // The run's own team snapshot, grants included, not whatever the preset holds now.
        #expect(draft.team == state.facts.team && draft.team.count == 4 && draft.team[1].scope == "a.js")
        #expect(draft.executionPolicy == state.executionPolicy && draft.structuralReplans)
        #expect(draft.leadNotes == state.leadNotes)
        // Core does not keep these on the run, so they start off as on every new draft.
        #expect(!draft.askQuestions && !draft.localTools && !draft.manualRecovery)
        // Nothing else is missing: raising the limit is the only edit needed to submit.
        #expect(draft.problems.isEmpty)
        var raised = draft
        raised.executionPolicy?.maxWorkerBytes = 65_536
        let job = try raised.job(key: "k", project: project)
        #expect(job.goal == "Goal" && job.executionPolicy?.maxWorkerBytes == 65_536 && job.executionPolicy?.workspace == .gitWorktree)
        #expect(job.manualRecovery == nil && job.leadNotes == state.leadNotes)
        // A changed draft is a new reviewed run, never a retry of the stopped one.
        #expect(job.parent == nil && !job.shareHandoff)

        #expect(RunDraft(preset: "T", team: Self.team).repeatsRun == nil)
    }
}
