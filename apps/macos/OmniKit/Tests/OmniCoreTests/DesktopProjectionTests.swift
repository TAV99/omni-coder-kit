import CryptoKit
import Foundation
import Testing
@testable import OmniCore

/// Offline projection checks. Every payload follows native/IPC.md; no service or CLI is involved.
struct DesktopProjectionTests {
    static let team = #"[{"name":"Lead","role":"lead","provider":"codex","connection":"cli","permission":"prompt"},{"name":"Backend","role":"worker","provider":"claude","connection":"cli","permission":"edit","scope":"a.js","shared_files":["s.js"]},{"name":"Frontend","role":"worker","provider":"agy","connection":"cli","permission":"edit","scope":"b.js","shared_files":["s.js"],"fallback_workers":["Backend"]},{"name":"QA","role":"reviewer","provider":"codex","connection":"cli","permission":"prompt"}]"#

    static func snapshot(status: String = "running", phase: String = "plan", test: String? = "test.js",
                         gate: String = "null", graph: String = "null", through: Int = 1) throws -> CoreIPC.Snapshot {
        let testField = test.map { "\"\($0)\"" } ?? "null"
        let json = #"{"run":{"id":7,"key":"k","project":"/p","goal":"Goal","status":"\#(status)","phase":"\#(phase)","started":1800000000,"test":\#(testField),"team":\#(team),"rehearsal":false,"coordinated":\#(graph == "null" ? "false" : "true"),"interactive":true},"graph":\#(graph),"through_seq":\#(through),"gate":\#(gate),"turns":[],"chat_open":true}"#
        return try RPC.decoder().decode(CoreIPC.Snapshot.self, from: Data(json.utf8))
    }

    static func event(_ seq: Int, _ kind: String, _ message: String, agent: String = "Core", phase: String = "plan") throws -> CoreIPC.Event {
        let object: [String: Any] = ["seq": seq, "at": 1_800_000_000 + seq, "phase": phase, "agent": agent, "kind": kind, "message": message]
        return try RPC.decoder().decode(CoreIPC.Event.self, from: JSONSerialization.data(withJSONObject: object))
    }

    static let planV1 = #"{"kind":"plan","version":1,"reviewer":"QA","tasks":[{"id":"a","task":"A","worker":"Backend","depends_on":[],"writes":["a.js"]},{"id":"b","task":"B","worker":"Frontend","depends_on":["a"],"writes":["b.js"]}]}"#
    static let planV2 = #"{"kind":"plan","version":2,"reviewer":"QA","tasks":[{"id":"a","task":"A","worker":"Backend","depends_on":[],"writes":["a.js"]},{"id":"b","task":"B2","worker":"Frontend","depends_on":["a"],"writes":["b.js"]},{"id":"c","task":"C","worker":"Backend","depends_on":["b"],"writes":["c.js"]}]}"#

    @Test func planVersionShowsChangesWavesAndNamedReviewer() throws {
        var projection = Projection()
        let run = try Self.snapshot().run
        _ = try projection.consume([Self.event(1, "awaiting_input", Self.planV1), Self.event(2, "plan_change_requested", #"{"version":1,"note":"x"}"#, agent: "Human"),
                                    Self.event(3, "awaiting_input", Self.planV2)], run: run)
        let state = projection.render(try Self.snapshot(gate: Self.planV2, through: 3), manifest: nil, files: [], evidence: nil, problem: nil)
        let plan = try #require(state.plan)
        #expect(plan.version == 2 && plan.previousVersion == 1 && plan.reviewer == "QA")
        #expect(plan.added == ["c"] && plan.changed == ["b"] && plan.removed.isEmpty)
        #expect(plan.waves.map { $0.map(\.id) } == [["a"], ["b"], ["c"]])
        #expect(state.run.stage == .plan && state.run.planVersion == 2)
        // Workers stay idle through a change request: nothing is running.
        #expect(state.tasks.allSatisfy { !$0.state.isRunning })
    }

    @Test func leadMessagesTrackDeliveryAndNeverApprove() throws {
        var projection = Projection()
        let run = try Self.snapshot().run
        let entries = try projection.consume([
            Self.event(1, "awaiting_input", Self.planV1),
            Self.event(2, "lead_message", #"{"message_id":1,"text":"Why?"}"#, agent: "Human"),
            Self.event(3, "lead_message", #"{"message_id":2,"text":"And?"}"#, agent: "Human"),
            Self.event(4, "lead_delivered", #"{"message_id":1}"#, agent: "Lead"),
            Self.event(5, "lead_answer", #"{"message_id":1,"text":"Because."}"#, agent: "Lead"),
            Self.event(6, "lead_message", #"{"message_id":3,"text":"Later"}"#, agent: "Human"),
            Self.event(7, "lead_answer_failed", #"{"message_id":2,"text":"Lead could not answer this message."}"#, agent: "Lead"),
        ], run: run)
        #expect(!entries.contains { $0.kind == .approval })
        let active = projection.render(try Self.snapshot(gate: Self.planV1, through: 7), manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(active.lead.map(\.state) == [.answered, .failed, .queued])
        #expect(active.gate?.kind == "plan")
        let ended = projection.render(try Self.snapshot(status: "cancelled", through: 7), manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(ended.lead.last?.state == .undelivered)
    }

    /// After worker dialogue a retry plans afresh: a restored map can arrive without plan_restored,
    /// and only task_reused marks a checkpoint as actually used (IPC, Coordinated development).
    @Test func restoredCheckpointsAreNotCountedAsReuse() throws {
        let graph = #"{"id":7,"status":"running","attempt":1,"tasks":[{"id":"a","worker":"Backend","task":"A","status":"completed","depends_on":[],"writes":["a.js"],"wave":1,"reused":true},{"id":"b","worker":"Backend","task":"B","status":"running","depends_on":[],"writes":["b.js"],"wave":1}],"shared_files":{},"workspace_digest":"d"}"#
        var projection = Projection()
        let snapshot = try Self.snapshot(phase: "cook", graph: graph, through: 2)
        _ = try projection.consume([
            Self.event(1, "workspace_opened", #"{"attempt":1,"base":{},"restored":{"a":{"executor":"Backend","digest":"x"},"b":{"executor":"Backend","digest":"y"}}}"#, phase: "cook"),
            Self.event(2, "task_reused", #"{"id":"a","key":"k"}"#, phase: "cook"),
        ], run: snapshot.run)
        let state = projection.render(snapshot, manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.recovery.map(\.kind) == [.workspace, .reused])
        #expect(state.recovery[0].taskIDs == ["a", "b"] && state.recovery[1].taskIDs == ["a"])
        let nodes = try #require(state.graph).nodes
        #expect(nodes.first { $0.id == "a" }?.reused == true && nodes.first { $0.id == "b" }?.reused == false)
    }

    @Test func recoveryTimelineKeepsCountersApart() throws {
        let graph = #"{"id":7,"status":"running","attempt":2,"revision":1,"retries_remaining":1,"exhausted_providers":["agy"],"tasks":[{"id":"a","worker":"Backend","task":"A","status":"completed","depends_on":[],"writes":["a.js","s.js"],"wave":1,"task_attempt":1,"reused":true},{"id":"b","worker":"Frontend","executor":"Backend","task":"B","status":"queued","depends_on":["a","c"],"writes":["b.js","s.js"],"wave":2,"task_attempt":2,"reason":"quota"},{"id":"c","worker":"Backend","task":"C","status":"running","depends_on":[],"writes":["c.js"],"wave":1}],"shared_files":{"s.js":{"path":"s.js","first":"a","second":"b","status":"resolved","method":"three_way"}},"workspace_digest":"d"}"#
        var projection = Projection()
        let snapshot = try Self.snapshot(phase: "cook", graph: graph, through: 9)
        _ = try projection.consume([
            Self.event(1, "task_failed", #"{"id":"b","reason":"quota"}"#, agent: "Frontend", phase: "cook"),
            Self.event(2, "replan_requested", #"{"revision":0,"failed":["b"],"retries_remaining":2}"#, phase: "cook"),
            Self.event(3, "graph_revised", #"{"revision":1,"retries_remaining":1,"changes":[{"id":"b","worker":"Backend"}]}"#, agent: "Lead", phase: "cook"),
            Self.event(4, "workspace_opened", #"{"attempt":2,"base":{},"restored":{"a":{"executor":"Backend","digest":"x"}}}"#, phase: "cook"),
            Self.event(5, "task_reused", #"{"id":"a","key":"k"}"#, phase: "cook"),
            Self.event(6, "turn_finished", #"{"id":"c","provider":"claude","model":"","skills":["s"],"input_files":["c.js"],"elapsed_ms":1200}"#, agent: "Backend", phase: "cook"),
        ], run: snapshot.run)
        let state = projection.render(snapshot, manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.recovery.map(\.kind) == [.failed, .replan, .revised, .workspace, .reused])
        #expect(state.recovery[2].revision == 1 && state.recovery[2].retriesRemaining == 1)
        let graphView = try #require(state.graph)
        #expect(graphView.attempt == 2 && graphView.revision == 1 && graphView.exhausted == [.agy])
        let b = try #require(graphView.nodes.first { $0.id == "b" })
        #expect(b.owner == "Frontend" && b.executor == "Backend" && b.attempt == 2 && b.blockedBy == ["c"])
        #expect(graphView.nodes.first { $0.id == "a" }?.reused == true)
        #expect(graphView.shared.count == 1 && graphView.shared[0].method == "three_way")
        #expect(graphView.waves.map { $0.map(\.id) } == [["a", "c"], ["b"]])
        let turn = try #require(state.telemetry.first)
        #expect(turn.model == nil && turn.inputFiles == ["c.js"] && turn.provider == .claude && turn.executor == "Backend")
    }

    @Test func correctionClearsEvidenceAndGeneralFindingHasNoLine() throws {
        let review = #"{"verdict":"NEEDS_FIX","notes":"Check sums","findings":[{"id":"F1","task_id":"b","severity":"must_fix","title":"Wrong","suggestion":"Add","path":"b.js","line":3},{"id":"F2","task_id":"a","severity":"suggestion","title":"General","suggestion":"","path":null,"line":null}]}"#
        let gate = #"{"kind":"correction","version":1,"findings":[{"id":"F1","task_id":"b","severity":"must_fix","title":"Wrong","suggestion":"Add","path":"b.js","line":3},{"id":"F2","task_id":"a","severity":"suggestion","title":"General","suggestion":"","path":null,"line":null}]}"#
        var projection = Projection()
        let snapshot = try Self.snapshot(phase: "check", gate: gate, through: 6)
        _ = try projection.consume([
            Self.event(1, "awaiting_input", Self.planV1),
            Self.event(1, "stage_started", "Build", phase: "test"),
            Self.event(2, "tests_passed", #"{"test":"test.js","digest":"t1","report":"passed count 1","base":{}}"#, phase: "test"),
            Self.event(3, "structured_review", review, agent: "QA", phase: "check"),
        ], run: snapshot.run)
        var state = projection.render(snapshot, manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.validation.build == .skipped && state.validation.tests == .passed && state.validation.testedDigest == "t1")
        #expect(state.correctableFindings(for: "b").map(\.id) == ["F1"])
        let general = try #require(state.reviews.first { $0.taskID == "a" }?.findings.first)
        #expect(general.location == nil && general.line == nil)
        #expect(state.reviews.first { $0.taskID == "b" }?.findings.first?.location == "b.js:3")
        #expect(state.assessment?.notes == "Check sums")
        _ = try projection.consume([Self.event(4, "correction_requested", #"{"version":1,"task_id":"b","finding_ids":["F1"],"note":""}"#, agent: "Human", phase: "check")], run: snapshot.run)
        state = projection.render(try Self.snapshot(phase: "fix", through: 4), manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.validation.revalidating && state.validation.tests == .pending && state.validation.testedDigest == nil)
        #expect(state.testReport == nil)
        _ = try projection.consume([Self.event(5, "structured_review", review.replacingOccurrences(of: "NEEDS_FIX", with: "APPROVE"), agent: "QA", phase: "check")], run: snapshot.run)
        state = projection.render(try Self.snapshot(phase: "check", through: 5), manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(!state.validation.revalidating && state.assessments.count == 2)
    }

    @Test func candidateIsRunLevelWithSharedPathsOnce() throws {
        let graph = #"{"id":7,"status":"awaiting_human","attempt":1,"tasks":[{"id":"a","worker":"Backend","task":"A","status":"completed","depends_on":[],"writes":["a.js","s.js"],"wave":1},{"id":"b","worker":"Frontend","task":"B","status":"completed","depends_on":[],"writes":["b.js","s.js"],"wave":1}],"shared_files":{},"workspace_digest":"d"}"#
        let snapshot = try Self.snapshot(status: "awaiting_human", phase: "accept", graph: graph, through: 2)
        var projection = Projection()
        _ = try projection.consume([Self.event(1, "file_merged", #"{"path":"s.js","method":"editor","digest":"x","first":"a","second":"b"}"#, phase: "cook")], run: snapshot.run)
        let manifest = try RPC.decoder().decode(CoreIPC.Manifest.self, from: Data(#"{"id":7,"digest":"review","files":[{"path":"a.js","created":false},{"path":"n.js","created":true},{"path":"s.js","created":false}]}"#.utf8))
        let evidence = try RPC.decoder().decode(CoreIPC.TestEvidence.self, from: Data(#"{"test":"test.js","digest":"tested","report":"ok","base":{}}"#.utf8))
        let files = [FileChange(path: "s.js", added: 2, removed: 1, diff: "+x")]
        var state = projection.render(snapshot, manifest: manifest, files: files, evidence: evidence, problem: nil)
        let candidate = try #require(state.candidate)
        #expect(candidate.files.map(\.path) == ["a.js", "n.js", "s.js"])
        #expect(candidate.files[2].owners == ["Backend", "Frontend"] && candidate.files[2].method == "editor")
        #expect(candidate.files[1].created)
        #expect(candidate.reviewedDigest == "review" && candidate.testedDigest == "tested" && candidate.decision == .pending)
        #expect(state.tasks.allSatisfy { $0.draft == nil && $0.state == .proposed })
        #expect(state.run.stage == .accept)
        _ = try projection.consume([Self.event(2, "candidate_rejected", #"{"digest":"review","accept":false}"#, agent: "Human", phase: "accept")], run: snapshot.run)
        state = projection.render(try Self.snapshot(status: "rejected", phase: "accept", graph: graph.replacingOccurrences(of: "awaiting_human", with: "rejected")),
                                  manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.candidate == nil && state.candidateRejected && state.run.stage == .accept)
        #expect(state.tasks.allSatisfy { $0.state == .rejected })
    }

    @Test func staleCandidateKeepsTheProblemAndNoActions() throws {
        let snapshot = try Self.snapshot(status: "awaiting_human", phase: "accept", through: 0)
        let state = Projection().render(snapshot, manifest: nil, files: [], evidence: nil, problem: "Source changed: a.js")
        #expect(state.candidate == nil && state.problem == "Source changed: a.js" && !state.candidateRejected)
    }

    @Test func failureBeforePlanningOffersRunRetry() throws {
        let state = Projection().render(try Self.snapshot(status: "failed", phase: "think", test: nil), manifest: nil, files: [], evidence: nil, problem: nil)
        #expect(state.tasks.isEmpty && state.facts.canRetry && state.facts.mode == .live)
        #expect(state.validation.tests == .skipped)
        #expect(!Projection().render(try Self.snapshot(status: "awaiting_human"), manifest: nil, files: [], evidence: nil, problem: nil).facts.canRetry)
    }
}

struct RunDraftTests {
    static func agent(_ name: String, _ role: CoreIPC.Role, _ permission: CoreIPC.Permission = .prompt, scope: String? = nil) -> CoreIPC.Agent {
        var agent = CoreIPC.Agent(name: name, role: role, provider: .claude, permission: permission)
        agent.scope = scope
        return agent
    }

    static let base = [agent("Lead", .lead), agent("Worker", .worker, .edit, scope: "a.js"), agent("QA", .reviewer)]

    @Test func rehearsalStripsGrantsAndNeedsNoTest() {
        var draft = RunDraft(goal: "Try", preset: "T", team: Self.base, mode: .rehearse)
        draft.team[1].skills = ["s"]
        #expect(draft.problems.isEmpty)
        #expect(draft.submittedTeam[1].scope == nil && draft.submittedTeam[1].skills == nil && draft.submittedTeam[1].permission == .prompt)
        #expect(draft.coreMode == .rehearse)
    }

    @Test func aReviewerScopeGrantsReadAndFollowsCoresPathRule() throws {
        var draft = RunDraft(goal: "Fix", preset: "T", team: Self.base, mode: .coordinate, test: "test.js")
        #expect(draft.team[2].permission == .prompt && draft.team[2].readScope.isEmpty)
        draft.team[2].readScope = "test.js"
        #expect(draft.team[2].permission == .read && draft.team[2].scope == "test.js" && draft.problems.isEmpty)
        let reviewer = try #require(draft.job(key: "k", project: FileManager.default.temporaryDirectory).team.first { $0.role == .reviewer })
        #expect(reviewer.permission == .read && reviewer.scope == "test.js")
        // Clearing it returns to prompt-only, so nothing is read and the record says so.
        draft.team[2].readScope = ""
        #expect(draft.team[2].permission == .prompt && draft.team[2].scope == nil)

        for good in ["tests", "tests/", "src/lib/a.js"] { #expect(CoreIPC.Agent.isReadScope(good), "\(good)") }
        for bad in ["", ".", "./a", "/abs", "a/../b", "a//b", ".git", "a\\b", "c:x", "a\nb", String(repeating: "a", count: 513)] {
            #expect(!CoreIPC.Agent.isReadScope(bad), "\(bad)")
        }
        draft.team[2].readScope = ".env"
        #expect(draft.problems == ["Phạm vi đọc của QA phải là tệp hoặc thư mục tương đối trong dự án, không bắt đầu bằng dấu chấm."])
        // Rehearsal drops every grant, so the same scope is no problem there.
        draft.mode = .rehearse
        #expect(draft.problems.isEmpty && draft.submittedTeam[2].permission == .prompt && draft.submittedTeam[2].scope == nil)
    }

    @Test func liveRefusesEditGrants() {
        var draft = RunDraft(goal: "Explain", preset: "T", team: Self.base, mode: .live)
        #expect(draft.problems.contains { $0.contains("Live") })
        draft.team[1] = Self.agent("Worker", .worker)
        #expect(draft.problems.isEmpty && draft.coreMode == .live)
    }

    @Test func developAndCoordinateNeedTestAndEditGrants() {
        var draft = RunDraft(goal: "Fix", preset: "T", team: Self.base, mode: .develop)
        #expect(draft.problems.contains { $0.contains("test") })
        draft.test = "../escape.js"
        #expect(draft.problems.contains { $0.contains("test") })
        draft.test = "test.js"
        #expect(draft.problems.isEmpty && draft.coreMode == .develop(test: "test.js"))
        draft.team[1] = Self.agent("Worker", .worker)
        #expect(draft.problems.contains { $0.contains("quyền sửa") })
    }

    @Test func onlyCoordinateAllowsSharedFilesAndFallbacks() {
        var team = Self.base + [Self.agent("Other", .worker, .edit, scope: "b.js")]
        team[1].sharedFiles = ["s.js"]
        team[3].sharedFiles = ["s.js"]
        team[3].fallbackWorkers = ["Worker"]
        var draft = RunDraft(goal: "Fix", preset: "T", team: team, mode: .develop, test: "test.js")
        #expect(draft.problems.contains { $0.contains("dùng chung") })
        #expect(draft.problems.contains { $0.contains("dự phòng") })
        draft.mode = .coordinate
        draft.manualRecovery = true
        #expect(draft.problems.isEmpty)
        draft.team[3].sharedFiles = nil
        #expect(draft.problems.contains { $0.contains("đúng hai") })
    }

    @Test func invalidTeamStaysEditableAndNeverSubmits() throws {
        let draft = RunDraft(goal: " ", preset: "T", team: [Self.agent("Lead", .lead)], mode: .rehearse)
        #expect(draft.problems.count >= 3)
        #expect(throws: IPCError.self) { try draft.job(key: "k", project: URL(filePath: "/tmp")) }
    }
}

@Suite struct TeamRoundTripTests {
    @Test func fallbackRoutesAndPinsSurviveARoundTrip() throws {
        let json = #"{"name":"Review","role":"reviewer","provider":"codex","permission":"prompt","connection":"cli","skills":["Check-Diff"],"skill_pins":{"Check-Diff":"\#(String(repeating: "a", count: 64))"},"fallback_clis":[{"provider":"claude","model":"sonnet"},{"provider":"agy"}]}"#
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let encoder = JSONEncoder(); encoder.keyEncodingStrategy = .convertToSnakeCase
        let agent = try decoder.decode(CoreIPC.Agent.self, from: Data(json.utf8))
        let again = try decoder.decode(CoreIPC.Agent.self, from: encoder.encode(agent))
        #expect(again == agent)
        #expect(again.skillPins?["Check-Diff"]?.count == 64)
        #expect(again.fallbackClis?.map(\.provider) == [.claude, .agy])
        #expect(again.pinsMatchSkills)
        var edited = again
        edited.skills = ["Check-Diff", "Other"]
        #expect(!edited.pinsMatchSkills)
    }
}

@Suite struct CoreAdditionsTests {
    private let decoder = RPC.decoder()

    @Test func timelineTextComesFromSelectedFieldsOnly() throws {
        let json = #"""
        {"id":3,"parent":null,"through_seq":40,"next_after":40,"has_more":false,"items":[
         {"seq":9,"at":1,"phase":"cook","agent":"Backend","kind":"task_started","plan_version":1,"attempt":1,"revision":1,
          "data":{"id":"b","owner":"Frontend","executor":"Backend","task_attempt":2,"wave":2}},
         {"seq":10,"at":2,"phase":"plan","agent":"Lead","kind":"graph_revised","plan_version":1,"attempt":1,"revision":1,
          "data":{"changes":[{"id":"b","from_worker":"Frontend","worker":"Backend","from_depends_on":[],"depends_on":["a"]}],"retries_remaining":1}},
         {"seq":11,"at":3,"phase":"check","agent":"QA","kind":"cli_observation","plan_version":1,"attempt":1,"revision":1,
          "data":{"role":"reviewer","provider":"agy","outcome":"quota","skipped":true,"index":1}},
         {"seq":12,"at":3,"phase":"plan","agent":"Core","kind":"replan_requested","plan_version":1,"attempt":1,"revision":0,
          "data":{"failed":{"b":"quota"},"retries_remaining":2}},
         {"seq":13,"at":4,"phase":"check","agent":"Core","kind":"something_new","plan_version":null,"attempt":null,"revision":null,"data":{}}]}
        """#
        let page = try decoder.decode(CoreIPC.Timeline.self, from: Data(json.utf8))
        let lines = page.items.map(\.text)
        #expect(lines[0] == "b bắt đầu · Backend thay Frontend · đợt 2 · lần 2")
        #expect(lines[1] == "Đồ thị sửa: b → Backend (từ Frontend) · còn 1 lần sửa đồ thị")
        #expect(lines[2] == "Reviewer: bỏ qua Antigravity CLI vì đã hết hạn mức trong run")
        #expect(page.items[2].category == .quota)
        // An unfamiliar kind is shown by name, never as success.
        #expect(lines[3] == "Core nhờ Lead lập lại kế hoạch cho b (hết hạn mức CLI) · còn 2 lần sửa đồ thị")
        #expect(lines[4] == "something_new" && page.items[4].category == .run)
    }

    @Test func exportedPatchHashCoversExactBytes() throws {
        let patch = "diff --git a/b.js b/b.js\r\n+x\n"
        let sha = "9b1f7d5d0fd0ba3e8f88bd0c50bd9e19bd8b6f2bbfe8a2f80e4e7f0b4b8c5f3e"
        let real = SHA256Hex.of(patch)
        let good = try decoder.decode(CoreIPC.ExportedPatch.self, from: Data(#"{"id":2,"digest":"d","patch":"\#(patch.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n"))","patch_sha256":"\#(real)"}"#.utf8))
        #expect(good.verified)
        let bad = try decoder.decode(CoreIPC.ExportedPatch.self, from: Data(#"{"id":2,"digest":"d","patch":"x","patch_sha256":"\#(sha)"}"#.utf8))
        #expect(!bad.verified)
    }

    @Test func inventoryKeepsSkillAndAgentNamesExactly() throws {
        let json = #"""
        {"project":"/p","sources":{"skills":"ok","mcp":"absent","plugins":"ok"},
         "skills":{"check_diff":{"status":"available","bytes":12,"sha256":"ab"},"Other-One":{"status":"blocked"}},
         "agents":{"Review_Bot":{"role":"reviewer","provider":"codex","model":"","skills":["check_diff"],"fallback_workers":[],
           "fallback_clis":[{"provider":"claude","model":"sonnet"}],"skill_pins":{},"bytes":12,"ready":true,"issues":[]}},
         "policy":{"max_skills":10,"skill_bytes":49152,"mcp":"unsupported","plugins":"unsupported"},
         "mcp":{"docs_server":{"access":"unsupported"}},"plugins":{"lint@market":{"configured":true,"enabled":false}}}
        """#
        let inventory = try decoder.decode(CoreIPC.Extensions.self, from: Data(json.utf8))
        #expect(Set(inventory.skills.keys) == ["check_diff", "Other-One"])
        #expect(inventory.agents["Review_Bot"]?.fallbackClis?.first?.model == "sonnet")
        #expect(inventory.mcp.keys.first == "docs_server" && inventory.plugins["lint@market"]?.enabled == false)
    }

    @Test func coreWavesAndBlockedByWinOverDerivedOnes() throws {
        let graph = GraphSummary(attempt: 1, revision: 0, retriesRemaining: 2, exhausted: [], nodes: [
            GraphNodeView(id: "a", task: "A", owner: "W1", executor: "W1", status: "queued", wave: 1, attempt: nil, reused: false,
                          dependsOn: [], writes: [], reason: nil, blockedBy: []),
            GraphNodeView(id: "b", task: "B", owner: "W1", executor: "W1", status: "queued", wave: 1, attempt: nil, reused: false,
                          dependsOn: [], writes: [], reason: nil, blockedBy: []),
        ], shared: [], workspaceDigest: nil, order: [["a"], ["b"]])
        // Same executor: Core serializes them into two waves although both say wave 1.
        #expect(graph.waves.map { $0.map(\.id) } == [["a"], ["b"]])
    }
}

enum SHA256Hex {
    static func of(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// P3 fixtures: Git readiness states and draft text, decoded exactly as Core sends them.
@Suite struct GitHandoffTests {
    private let decoder = RPC.decoder()
    private let digest = String(repeating: "a", count: 64)

    private func status(_ json: String) throws -> CoreIPC.GitStatus {
        try decoder.decode(CoreIPC.GitStatus.self, from: Data(json.utf8))
    }

    @Test func onlyReadyOffersTheTerminalCommand() throws {
        let ready = try status(#"{"id":4,"status":"awaiting_human","state":"ready","can_commit":true,"digest":"\#(digest)","tested_digest":"bb","test":"test.js","file_count":2,"head":"\#(String(repeating: "1", count: 40))","branch":"codex/omni-4-aaaaaaaaaaaa"}"#)
        #expect(ready.command == "omni-core git-commit 4 \(digest)")
        for state in ["not_repository", "git_unavailable", "identity_required", "signing_required", "base_mismatch",
                      "branch_exists", "project_active", "stale", "pending_decision", "rejected", "integrated", "unavailable"] {
            let other = try status(#"{"id":4,"status":"awaiting_human","state":"\#(state)","can_commit":false,"digest":"\#(digest)"}"#)
            #expect(other.command == nil, "\(state) must not offer a command")
        }
    }

    @Test func committedAndRecoveredReceiptsKeepTheirRefs() throws {
        let committed = try status(#"{"id":4,"status":"awaiting_human","state":"committed","can_commit":false,"head":"2222","branch":"codex/omni-4-aaaaaaaaaaaa","commit":"3333","base_head":"1111","recovered":true,"digest":"\#(digest)"}"#)
        #expect(committed.commit == "3333" && committed.baseHead == "1111" && committed.head == "2222")
        #expect(committed.recovered == true && committed.command == nil)
        let moved = try status(#"{"id":4,"status":"failed","state":"branch_changed","can_commit":false,"branch":"codex/omni-4-aaaaaaaaaaaa","commit":"3333","base_head":"1111","recovered":false}"#)
        #expect(moved.state == "branch_changed" && moved.recovered == false && moved.command == nil)
    }

    @Test func olderCoreHasNoGitOrDraftMethods() throws {
        let health = try decoder.decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":["v1.ship","v1.export_patch"]}"#.utf8))
        #expect(health.supports("v1.ship") && !health.supports("v1.git_status") && !health.supports("v1.ship_draft"))
    }

    @Test func draftDecodesAsLocalUnpublishedCopy() throws {
        let json = ###"{"id":4,"digest":"\###(digest)","tested_digest":"bb","published":false,"suggested_branch":"codex/omni-4-aaaaaaaaaaaa","pull_request":{"title":"Apply reviewed changes from Omni run 4","body":"## Changes\n\n- Update `b.js`","draft":true},"release_notes":"## Proposed changes\n\n- Update `b.js`"}"###
        let draft = try decoder.decode(CoreIPC.ShipDraft.self, from: Data(json.utf8))
        #expect(draft.pullRequest.draft && !draft.published && draft.releaseNotes.hasSuffix("`b.js`"))
    }

    @Test func gitReceiptsReadAsBranchEvents() throws {
        let json = #"""
        {"id":4,"parent":null,"through_seq":9,"next_after":9,"has_more":false,"items":[
         {"seq":8,"at":1,"phase":"accept","agent":"Core","kind":"git_prepared","plan_version":1,"attempt":1,"revision":0,
          "data":{"head":"1111111111111111","branch":"codex/omni-4-aaaaaaaaaaaa","commit":"3333333333333333","digest":"aa"}},
         {"seq":9,"at":2,"phase":"accept","agent":"Core","kind":"git_committed","plan_version":1,"attempt":1,"revision":0,
          "data":{"head":"1111111111111111","branch":"codex/omni-4-aaaaaaaaaaaa","commit":"3333333333333333","digest":"aa"}}]}
        """#
        let page = try decoder.decode(CoreIPC.Timeline.self, from: Data(json.utf8))
        #expect(page.items.map(\.category) == [.approval, .approval])
        #expect(page.items[1].text == "Đã tạo nhánh codex/omni-4-aaaaaaaaaaaa · commit 333333333333")
    }
}

/// P4 fixtures: local GitHub draft receipts, decoded exactly as Core sends them.
@Suite struct GitHubReceiptTests {
    private let decoder = RPC.decoder()
    private let digest = String(repeating: "c", count: 64)

    private func receipt(id: Int64 = 5, kind: String, state: String, url: String?) -> String {
        let link = url.map { "\"\($0)\"" } ?? "null"
        return """
        {"id":\(id),"kind":"\(kind)","digest":"\(digest)","repo":"acme/shop","repo_id":"R_1","visibility":"PRIVATE",\
        "reference":"\(kind == "pr" ? "main" : "v1.2.0")","branch":"codex/omni-5-cccccccccccc","base_head":"1111","commit":"2222",\
        "title_sha256":"aa","body_sha256":"bb","state":"\(state)","url":\(link),"at":1765700000}
        """
    }

    private func status(_ json: String) throws -> CoreIPC.GitHubStatus {
        try decoder.decode(CoreIPC.GitHubStatus.self, from: Data(json.utf8))
    }

    @Test func emptySlotsMeanNoRecordedAttempt() throws {
        let empty = try status(#"{"id":5,"pr":null,"release":null}"#)
        #expect(empty.pr == nil && empty.release == nil && empty.belongs(to: 5))
    }

    @Test func pendingOffersOnlyTheReadOnlyCheck() throws {
        let pending = try status(#"{"id":5,"pr":\#(receipt(kind: "pr", state: "pending", url: nil)),"release":null}"#)
        #expect(pending.belongs(to: 5))
        #expect(pending.pr?.checkCommand == "omni-core github-check 5 \(digest) acme/shop pr main")
        #expect(pending.pr?.at == Date(timeIntervalSince1970: 1765700000))
    }

    @Test func slotsAreIndependentAndVerifiedHasAURL() throws {
        let json = #"{"id":5,"pr":\#(receipt(kind: "pr", state: "pending", url: nil)),"release":\#(receipt(kind: "release", state: "verified", url: "https://github.com/acme/shop/releases/tag/untagged-1"))}"#
        let mixed = try status(json)
        #expect(mixed.belongs(to: 5))
        #expect(mixed.pr?.state == "pending" && mixed.release?.state == "verified")
        #expect(mixed.release?.checkCommand == nil && mixed.release?.reference == "v1.2.0")
    }

    @Test func repliesForAnotherRunOrKindAreRefused() throws {
        let other = try status(#"{"id":5,"pr":\#(receipt(id: 9, kind: "pr", state: "pending", url: nil)),"release":null}"#)
        #expect(!other.belongs(to: 5))
        #expect(!(try status(#"{"id":9,"pr":null,"release":null}"#)).belongs(to: 5))
        let swapped = try status(#"{"id":5,"pr":\#(receipt(kind: "release", state: "pending", url: nil)),"release":null}"#)
        #expect(!swapped.belongs(to: 5))
        let urlless = try status(#"{"id":5,"pr":\#(receipt(kind: "pr", state: "verified", url: nil)),"release":null}"#)
        #expect(!urlless.belongs(to: 5))
    }

    @Test func olderCoreWithoutReceiptsKeepsOfflineShip() throws {
        let health = try decoder.decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":["v1.ship","v1.ship_draft","v1.git_status"]}"#.utf8))
        #expect(health.supports("v1.ship_draft") && !health.supports("v1.github_status"))
    }

    @Test func receiptEventsReadAsDraftsNotPublication() throws {
        let json = #"""
        {"id":5,"parent":null,"through_seq":12,"next_after":12,"has_more":false,"items":[
         {"seq":11,"at":1,"phase":"ship","agent":"Human","kind":"github_pending","plan_version":1,"attempt":1,"revision":0,
          "data":{"kind":"release","repo":"acme/shop","reference":"v1.2.0","commit":"2222","state":"pending","url":null}},
         {"seq":12,"at":2,"phase":"ship","agent":"Core","kind":"github_verified","plan_version":1,"attempt":1,"revision":0,
          "data":{"kind":"pr","repo":"acme/shop","reference":"main","commit":"2222","state":"verified","url":"https://github.com/acme/shop/pull/7"}}]}
        """#
        let page = try decoder.decode(CoreIPC.Timeline.self, from: Data(json.utf8))
        #expect(page.items.map(\.text) == ["Terminal gửi release nháp lên acme/shop · v1.2.0 · chưa rõ kết quả",
                                           "Đã thấy PR nháp trên acme/shop · main"])
        #expect(page.items.allSatisfy { $0.category == .approval })
    }
}

/// P5 fixtures: cached GitHub tracking slots, decoded exactly as Core sends them.
@Suite struct GitHubTrackingTests {
    private let decoder = RPC.decoder()

    private func tracking(_ json: String) throws -> CoreIPC.GitHubTracking {
        try decoder.decode(CoreIPC.GitHubTracking.self, from: Data(json.utf8))
    }

    private let pr = #"{"seq":40,"at":1797199000,"kind":"pr","state":"open","commit":"2222","url":"https://github.com/org/demo/pull/7","number":7,"review":"review_required","merge_state":"blocked","base_head":"3333","base_changed":true,"merge_commit":null,"ci":{"state":"partial","total":3,"passed":2,"failed":0,"pending":0,"skipped":1,"unknown":0}}"#

    @Test func emptyResultMeansNoRefresh() throws {
        let empty = try tracking(#"{"id":3,"pr":null,"release":null}"#)
        #expect(empty.pr == nil && empty.release == nil && empty.belongs(to: 3))
    }

    @Test func currentObservationKeepsCIReviewAndTargetApart() throws {
        let current = try tracking(#"{"id":3,"pr":{"seq":40,"at":1797199000,"outcome":"ok","reason":null,"last_success":\#(pr)},"release":null}"#)
        #expect(current.belongs(to: 3))
        let seen = try #require(current.pr?.lastSuccess)
        #expect(seen.ci?.state == "partial" && seen.review == "review_required" && seen.baseChanged == true)
        #expect(seen.commit == "2222" && seen.mergeCommit == nil)
        // A partial or skipped summary is never called passing.
        #expect(CoreIPC.TimelineItem.ci("partial") != CoreIPC.TimelineItem.ci("passed"))
        #expect(!CoreIPC.TimelineItem.ci("skipped").contains("đạt") && !CoreIPC.TimelineItem.ci("partial").hasPrefix("đạt"))
    }

    @Test func failedRefreshAfterSuccessKeepsOldDataWithItsOwnTime() throws {
        let old = try tracking(#"{"id":3,"pr":{"seq":44,"at":1797200000,"outcome":"failed","reason":"head_changed","last_success":\#(pr)},"release":null}"#)
        #expect(old.belongs(to: 3))
        let slot = try #require(old.pr)
        #expect(slot.failed && slot.at > slot.lastSuccess!.at && slot.lastSuccess?.seq == 40)
        #expect(CoreIPC.TimelineItem.tracking(slot.reason) == "PR có commit mới, không còn là bản đã review")
    }

    @Test func failedFirstAttemptHasNoSuccess() throws {
        let first = try tracking(#"{"id":3,"pr":null,"release":{"seq":9,"at":1797200000,"outcome":"failed","reason":"release_replaced","last_success":null}}"#)
        #expect(first.belongs(to: 3) && first.release?.lastSuccess == nil)
        #expect(CoreIPC.TimelineItem.tracking("release_replaced") == "release đã bị thay bằng release khác")
    }

    @Test func publishedPrereleaseAndLegacyReleaseWithoutID() throws {
        let published = try tracking(#"{"id":3,"pr":null,"release":{"seq":12,"at":1797200000,"outcome":"ok","reason":null,"last_success":{"seq":12,"at":1797200000,"kind":"release","state":"published","commit":"2222","release_id":133,"prerelease":true,"url":"https://github.com/org/demo/releases/tag/v1.0"}}}"#)
        #expect(published.belongs(to: 3))
        #expect(CoreIPC.TimelineItem.remoteState("published", prerelease: true) == "đã phát hành (prerelease)")
        let legacy = try tracking(#"{"id":3,"pr":null,"release":{"seq":12,"at":1,"outcome":"ok","reason":null,"last_success":{"seq":12,"at":1,"kind":"release","state":"draft","commit":"2222","prerelease":false,"url":"https://github.com/org/demo/releases/tag/untagged-1"}}}"#)
        #expect(legacy.belongs(to: 3) && legacy.release?.lastSuccess?.releaseId == nil)
    }

    @Test func mergedPRKeepsTheReviewedCommitSeparate() throws {
        let merged = pr.replacingOccurrences(of: #""state":"open""#, with: #""state":"merged""#)
            .replacingOccurrences(of: #""merge_commit":null"#, with: #""merge_commit":"9999""#)
        let result = try tracking(#"{"id":3,"pr":{"seq":40,"at":1,"outcome":"ok","reason":null,"last_success":\#(merged)},"release":null}"#)
        #expect(result.pr?.lastSuccess?.commit == "2222" && result.pr?.lastSuccess?.mergeCommit == "9999")
    }

    @Test func answersForAnotherRunOrInconsistentSlotsAreRefused() throws {
        #expect(!(try tracking(#"{"id":4,"pr":null,"release":null}"#)).belongs(to: 3))
        let swapped = try tracking(#"{"id":3,"pr":null,"release":{"seq":40,"at":1,"outcome":"ok","reason":null,"last_success":\#(pr)}}"#)
        #expect(!swapped.belongs(to: 3))
        let stale = try tracking(#"{"id":3,"pr":{"seq":50,"at":1,"outcome":"ok","reason":null,"last_success":\#(pr)},"release":null}"#)
        #expect(!stale.belongs(to: 3))
    }

    @Test func trackingEventsReadAsObservations() throws {
        let json = #"""
        {"id":3,"parent":null,"through_seq":45,"next_after":45,"has_more":false,"items":[
         {"seq":44,"at":1,"phase":"ship","agent":"Human","kind":"github_observed","plan_version":1,"attempt":1,"revision":0,
          "data":{"kind":"pr","state":"open","review":"approved","ci":{"state":"skipped","total":1,"passed":0,"failed":0,"pending":0,"skipped":1,"unknown":0},"base_changed":true}},
         {"seq":45,"at":2,"phase":"ship","agent":"Human","kind":"github_refresh_failed","plan_version":1,"attempt":1,"revision":0,
          "data":{"kind":"release","reason":"tag_changed"}}]}
        """#
        let page = try decoder.decode(CoreIPC.Timeline.self, from: Data(json.utf8))
        #expect(page.items[0].text == "Đã quan sát PR: đang mở · review đã duyệt · CI chỉ có check bị bỏ qua · nhánh đích đã tiến")
        #expect(page.items[1].text == "Làm mới release trên GitHub lỗi: tag không còn trỏ tới commit đã review")
        #expect(page.items.map(\.category) == [.check, .error])
    }
}

/// P7 fixtures: thread merging, paging, keys and limits without a daemon.
@Suite struct ConversationThreadTests {
    private let decoder = RPC.decoder()

    private func item(_ id: Int, _ state: String, seq: Int64, answer: String? = nil) -> String {
        let reply = answer.map { "\"\($0)\"" } ?? "null"
        return #"{"message_id":\#(id),"question":"Câu \#(id)","answer":\#(reply),"state":"\#(state)","phase":"plan","sent_at":1797178700,"sent_seq":\#(seq),"delivered_at":null,"answered_at":null,"updated_seq":\#(seq),"context_message_ids":null}"#
    }

    private func page(id: Int64 = 17, parent: String = "null", through: Int64, next: String = "null",
                      canSend: Bool = true, _ items: [String]) throws -> CoreIPC.Conversation {
        let more = next != "null"
        let json = #"{"id":\#(id),"parent":\#(parent),"goal":"Xây form thanh toán","lead":"Lead","status":"running","can_send":\#(canSend),"max_messages":256,"max_text_bytes":8192,"through_seq":\#(through),"has_more":\#(more),"next_before":\#(next),"items":[\#(items.joined(separator: ","))]}"#
        return try decoder.decode(CoreIPC.Conversation.self, from: Data(json.utf8))
    }

    @Test func pagesMergeByMessageIDAndTheLaterStateWins() throws {
        var thread = ChatThread(page: try page(through: 30, next: "3", [item(3, "queued", seq: 21), item(4, "answered", seq: 30, answer: "Đã rõ")]))
        #expect(thread.hasOlder && thread.olderThrough == 30 && thread.goal == "Xây form thanh toán")
        // An older page pinned to through 30 repeats nothing newer.
        thread.mergeOlder(try page(through: 30, [item(1, "answered", seq: 12, answer: "A"), item(2, "failed", seq: 14, answer: "Lỗi")]))
        #expect(thread.items.map(\.messageId) == [1, 2, 3, 4] && !thread.hasOlder)
        // A stale copy of #3 never replaces a newer one.
        thread.mergeLatest(try page(through: 40, [item(3, "answered", seq: 40, answer: "Muộn")]))
        thread.merge([try decoder.decode(CoreIPC.ChatItem.self, from: Data(item(3, "queued", seq: 21).utf8))])
        #expect(thread.items.first { $0.messageId == 3 }?.state == "answered")
        #expect(thread.items.count == 4)
    }

    @Test func unresolvedRowsOutsideTheLatestPageAreFound() throws {
        var thread = ChatThread(page: try page(through: 20, [item(1, "queued", seq: 10), item(2, "answered", seq: 20, answer: "B")]))
        let latest = try page(through: 50, [item(5, "delivered", seq: 50)])
        thread.mergeLatest(latest)
        #expect(thread.unresolved(outside: latest) == [1])
    }

    @Test func anotherRunsPageNeverEntersThisThread() throws {
        var child = ChatThread(page: try page(id: 18, parent: "17", through: 5, []))
        child.mergeLatest(try page(id: 17, through: 90, [item(1, "answered", seq: 90, answer: "Cha")]))
        child.mergeOlder(try page(id: 17, through: 90, [item(2, "answered", seq: 90, answer: "Cha")]))
        #expect(child.items.isEmpty && child.parent == 17)
    }

    @Test func keysAndLimitsFollowTheContract() throws {
        let thread = ChatThread(page: try page(through: 1, []))
        let key = ChatThread.newKey(run: 17)
        #expect(key.utf8.count <= 80 && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        #expect(key != ChatThread.newKey(run: 17))
        // Vietnamese letters take up to three bytes each; the limit is UTF-8 bytes, not characters.
        let long = String(repeating: "Kiểm tra việc xác thực ", count: 300)
        #expect(long.count < 8192 && long.utf8.count > 8192 && !thread.fits(long))
        #expect(thread.fits("Tác vụ nào kiểm tra dữ liệu nhập?\nVà test hồi quy cần gì?"))
        #expect(!thread.fits("   \n ") && !thread.fits("a\0b"))
    }

    @Test func olderCoreKeepsTheLegacyInbox() throws {
        let health = try decoder.decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":["v1.send_lead_message"]}"#.utf8))
        #expect(!health.supports("v1.chat") && !health.supports("v1.conversation"))
    }
}

/// P8 fixtures: gate decoding, normalized answers and Core's limits, without a daemon.
@Suite struct QuestionDraftTests {
    private let decoder = RPC.decoder()

    private var gate: CoreIPC.Gate {
        get throws {
            try decoder.decode(CoreIPC.Gate.self, from: Data(#"{"kind":"clarification","question_id":"q1","version":1,"questions":[{"id":"methods","type":"multiple","label":"Phương thức đăng nhập?","required":true,"choices":[{"id":"email","label":"Email","recommended":false},{"id":"apple","label":"Apple","recommended":true}],"allow_other":true},{"id":"plan","type":"single","label":"Gói nào?","required":true,"choices":[{"id":"free","label":"Miễn phí"},{"id":"pro","label":"Pro"}],"allow_other":false},{"id":"deadline","type":"text","label":"Hạn chót?","required":false}]}"#.utf8))
        }
    }

    private func group(state: String, version: Int = 1) throws -> CoreIPC.QuestionGroup {
        let answered = state == "answered"
        return try decoder.decode(CoreIPC.QuestionGroup.self, from: Data(#"{"kind":"clarification","question_id":"q1","version":\#(version),"questions":[],"opened_seq":5,"answered_seq":\#(answered ? "9" : "null"),"answers":\#(answered ? "[]" : "null"),"state":"\#(state)"}"#.utf8))
    }

    @Test func answersFollowDeclaredOrderAndOmitBlankOptionals() throws {
        let questions = try #require(try gate.questions)
        var draft = QuestionDraft()
        draft.selected["methods"] = ["apple", "email"]
        draft.other["methods"] = "  "
        draft.selected["plan"] = ["pro"]
        draft.text["deadline"] = " \n"
        #expect(draft.problems(for: questions).isEmpty)
        #expect(draft.answers(for: questions) == [
            .init(id: "methods", selected: ["email", "apple"]),
            .init(id: "plan", selected: ["pro"])
        ])
        // A custom value counts as a selection and the text answer is kept exactly.
        draft.selected["methods"] = []
        draft.other["methods"] = "Đăng nhập bằng mã một lần"
        draft.text["deadline"] = "Thứ Sáu tuần sau"
        #expect(draft.answers(for: questions) == [
            .init(id: "methods", selected: [], other: "Đăng nhập bằng mã một lần"),
            .init(id: "plan", selected: ["pro"]),
            .init(id: "deadline", text: "Thứ Sáu tuần sau")
        ])
    }

    @Test func requiredSingleAndByteLimitsAreChecked() throws {
        let questions = try #require(try gate.questions)
        var draft = QuestionDraft()
        #expect(draft.problems(for: questions).count == 2)
        draft.selected["methods"] = ["email"]
        draft.selected["plan"] = ["free", "pro"]
        #expect(draft.problems(for: questions) == ["“Gói nào?” chỉ nhận một lựa chọn."])
        draft.selected["plan"] = ["free"]
        // Vietnamese letters take up to three bytes: 700 characters exceed 2048 bytes.
        draft.text["deadline"] = String(repeating: "ệ", count: 700)
        #expect(draft.problems(for: questions).count == 1)
        draft.text["deadline"] = String(repeating: "ệ", count: 600)
        #expect(draft.problems(for: questions).isEmpty)
    }

    @Test func answersEncodeOnlyTheirOwnShape() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let text = String(decoding: try encoder.encode(CoreIPC.QuestionAnswer(id: "deadline", text: "Thứ Sáu")), as: UTF8.self)
        let choice = String(decoding: try encoder.encode(CoreIPC.QuestionAnswer(id: "m", selected: ["a"])), as: UTF8.self)
        #expect(text == #"{"id":"deadline","text":"Thứ Sáu"}"#)
        #expect(choice == #"{"id":"m","selected":["a"]}"#)
    }

    @Test func onlyTheMatchingLiveGateOpensAForm() throws {
        let live = try gate
        #expect(live.isClarification && live.questions?.first?.choices?.last?.recommended == true)
        #expect(live.opens(try group(state: "open")))
        #expect(!live.opens(try group(state: "open", version: 2)))
        #expect(!live.opens(try group(state: "answered")))
        #expect(!live.opens(try group(state: "interrupted")))
    }

    @Test func questionJobsRequireInteractiveMode() throws {
        let agents: [CoreIPC.Agent] = [.init(name: "Lead", role: .lead, provider: .codex)]
        let project = URL(filePath: NSTemporaryDirectory())
        #expect(throws: IPCError.invalidRequest) {
            try CoreIPC.Job(key: "k", project: project, goal: "g", team: agents, mode: .rehearse, interactiveQuestions: true)
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let on = String(decoding: try encoder.encode(try CoreIPC.Job(key: "k", project: project, goal: "g", team: agents,
                                                                   mode: .rehearse, interactive: true, interactiveQuestions: true)), as: UTF8.self)
        let off = String(decoding: try encoder.encode(try CoreIPC.Job(key: "k", project: project, goal: "g", team: agents,
                                                                    mode: .rehearse, interactive: true)), as: UTF8.self)
        #expect(on.contains(#""interactive_questions":true"#) && !off.contains("interactive_questions"))
    }
}

/// P9 fixtures: card decoding and deck merging without a daemon.
@Suite struct AgentDeckTests {
    private let decoder = RPC.decoder()

    private func card(_ id: String, seq: Int64, status: String = "running", reused: Bool = false) -> String {
        #"{"card_id":"\#(id)","role":"\#(id.hasPrefix("reviewer") ? "reviewer" : "worker")","task_id":\#(id.hasPrefix("reviewer") ? "null" : "\"\(id.dropFirst(7))\""),"owner":"Frontend","executor":"Backend","status":"\#(status)","wave":2,"depends_on":["a"],"reused":\#(reused),"first_seq":\#(seq),"attempts":[{"workspace_attempt":1,"task_attempt":1,"executor":"Frontend","state":"failed","reason":"quota","turn_id":2,"provider":"agy","model":"","configured_provider":"agy","configured_model":"","elapsed_ms":80,"reused":false,"started_seq":60,"finished_seq":66,"observations":[{"seq":64,"provider":"agy","model":"","outcome":"quota","skipped":false,"elapsed_ms":75}]}]}"#
    }

    private func page(id: Int64 = 17, through: Int64, next: Int64? = nil, _ cards: [String]) throws -> CoreIPC.AgentsPage {
        try decoder.decode(CoreIPC.AgentsPage.self, from: Data(#"{"id":\#(id),"through_seq":\#(through),"lead":"Lead","cards":[\#(cards.joined(separator: ","))],"has_more":\#(next != nil),"next_after":\#(next.map(String.init) ?? "null")}"#.utf8))
    }

    @Test func pagesMergeByCardIDInFirstSequenceOrder() throws {
        var deck = AgentDeck(first: try page(through: 90, next: 50, [card("worker:b", seq: 50)]))
        deck.merge(try page(through: 90, [card("worker:a", seq: 40), card("reviewer:review", seq: 80)]))
        #expect(deck.cards.map(\.cardId) == ["worker:a", "worker:b", "reviewer:review"])
        // A later state replaces the card; an older upper bound or another run is ignored.
        deck.merge(try page(through: 95, [card("worker:b", seq: 50, status: "completed")]))
        deck.merge(try page(through: 70, [card("worker:b", seq: 50, status: "failed")]))
        deck.merge(try page(id: 18, through: 99, [card("worker:z", seq: 51)]))
        #expect(deck.cards.count == 3 && deck.cards[1].status == "completed" && deck.throughSeq == 95)
        let moved = deck.cards[1]
        #expect(moved.taskId == "b" && moved.attempts.first?.observations.first?.outcome == "quota")
        #expect(deck.cards[2].isReviewer && deck.cards[2].taskId == nil)
    }

    @Test func unknownValuesStayUnknown() throws {
        let json = #"{"workspace_attempt":0,"task_attempt":1,"executor":"Backend","state":"completed","reason":null,"turn_id":null,"provider":null,"model":null,"configured_provider":"claude","configured_model":"","elapsed_ms":null,"reused":true,"started_seq":9,"finished_seq":null,"observations":[]}"#
        let attempt = try decoder.decode(CoreIPC.AgentAttempt.self, from: Data(json.utf8))
        #expect(attempt.reused && attempt.turnId == nil && attempt.elapsedMs == nil && attempt.provider == nil)
        #expect(attempt.configuredProvider == "claude" && attempt.workspaceAttempt == 0)
    }
}

/// P6 fixtures: recovery status decoding and the persisted request key.
@Suite struct SessionRecoveryTests {
    @Test func statusDecodesAndUnknownStatesReadAsUnavailable() throws {
        let status = try RPC.decoder().decode(CoreIPC.RecoveryStatus.self, from: Data(#"{"id":17,"status":"interrupted","phase":"cook","state":"available","recovered_id":null,"pending_gate":"recovery","checkpoint_tasks":["a"],"interactive":true,"manual_recovery":true}"#.utf8))
        #expect(status.isAvailable && status.pendingGate == "recovery" && status.checkpointTasks == ["a"])
        let future = try RPC.decoder().decode(CoreIPC.RecoveryStatus.self, from: Data(#"{"id":17,"status":"interrupted","phase":null,"state":"later_state","recovered_id":null,"pending_gate":null,"checkpoint_tasks":[],"interactive":null,"manual_recovery":null}"#.utf8))
        #expect(!future.isAvailable && RustSession.recoveryReason(future.state).contains("later_state"))
    }

    @Test func oneKeyPerParentSurvivesUntilForgotten() {
        let keys = RecoveryKeys(home: "/private/tmp/test-" + UUID().uuidString)
        #expect(keys.key(for: 17) == nil)
        let key = keys.reserve(for: 17)
        #expect(keys.reserve(for: 17) == key && keys.key(for: 17) == key && keys.reserve(for: 18) != key)
        #expect(key.utf8.count <= 80 && key.hasPrefix("recover-17-"))
        // Another Core home never shares the key.
        #expect(RecoveryKeys(home: "/private/tmp/other-" + UUID().uuidString).key(for: 17) == nil)
        keys.forget(17)
        keys.forget(18)
        #expect(keys.key(for: 17) == nil)
    }

    @Test func olderCoresOfferNoSessionRecovery() throws {
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":["v1.retry"]}"#.utf8))
        #expect(!health.supports("v1.recovery_status") && !health.supports("v1.recover"))
    }
}

/// P10 fixtures: preview ordering, steering gate decoding, outcomes and keys.
@Suite struct SteeringFixtureTests {
    func preview(_ gen: Int, _ rev: Int, _ state: String, _ text: String, run: Int64 = 17, message: Int = 4) -> CoreIPC.ReplyPreview {
        try! RPC.decoder().decode(CoreIPC.ReplyPreview.self, from: Data(#"{"id":\#(run),"message_id":\#(message),"generation":\#(gen),"revision":\#(rev),"state":"\#(state)","text":"\#(text)"}"#.utf8))
    }

    @Test func previewsReplaceByGenerationAndRevision() {
        var book = PreviewBook(runID: 17)
        var ok = book.apply(preview(1, 1, "waiting", ""))
        #expect(ok && book.text(for: 4) == nil)
        book.apply(preview(1, 2, "live", "Hello"))
        book.apply(preview(1, 3, "live", "Hello world"))
        #expect(book.text(for: 4) == "Hello world")
        // A late read is ignored rather than appended.
        ok = book.apply(preview(1, 2, "live", "Hello"))
        #expect(!ok && book.text(for: 4) == "Hello world")
        // A provider change clears the old generation.
        book.apply(preview(2, 1, "waiting", ""))
        #expect(book.text(for: 4) == nil)
        book.apply(preview(2, 2, "live", "Fallback"))
        #expect(book.text(for: 4) == "Fallback")
        // After a Core restart the transient counters are zero: read as fresh.
        ok = book.apply(preview(0, 0, "unavailable", ""))
        #expect(ok && book.text(for: 4) == nil)
        book.apply(preview(3, 1, "live", "x"))
        book.apply(preview(3, 2, "discarded", ""))
        #expect(book.text(for: 4) == nil)
        // Another run never mixes in.
        ok = book.apply(preview(1, 1, "live", "other", run: 18))
        #expect(!ok)
        book.apply(preview(1, 1, "live", "a", message: 5))
        book.keep(only: [])
        #expect(book.previews.isEmpty)
    }

    @Test func steeringGateDecodes() throws {
        let gate = try RPC.decoder().decode(CoreIPC.Gate.self, from: Data(#"{"kind":"steering","request_id":"s1","version":1,"base_revision":0,"base_digest":"d","task_id":"b","before":"Test checkout","after":"Test checkout and keyboard navigation","proposal_digest":"p"}"#.utf8))
        #expect(gate.isSteering && gate.requestId == "s1" && gate.before == "Test checkout" && gate.baseRevision == 0)
        let snapshot = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":["v1.chat"]}"#.utf8))
        #expect(!snapshot.supports("v1.steer") && !snapshot.supports("v1.reply_preview") && !snapshot.supports("v1.decide_steering"))
    }

    @Test func outcomesExplainExpirationWithoutInstructions() throws {
        func item(_ kind: String, _ data: String) throws -> CoreIPC.TimelineItem {
            try RPC.decoder().decode(CoreIPC.TimelineItem.self, from: Data(#"{"seq":1,"at":0,"phase":"cook","agent":"Core","kind":"\#(kind)","plan_version":1,"attempt":null,"revision":null,"data":\#(data)}"#.utf8))
        }
        let requested = try #require(SteerOutcome(runID: 17, item: try item("steer_requested", #"{"request_id":"s1","task_id":"b","version":1}"#)))
        let expired = try #require(SteerOutcome(runID: 17, item: try item("steer_expired", #"{"request_id":"s1","version":1,"reason":"stale_target"}"#)))
        let merged = requested.followed(by: expired)
        #expect(merged.taskID == "b" && merged.summary.contains("hết hạn") && merged.summary.contains("cho b"))
        #expect(try item("steer_expired", #"{"request_id":"s1","reason":"proposal_failed"}"#).text.contains("Lead không đề xuất được"))
        #expect(SteerOutcome(runID: 17, item: try item("task_started", #"{"id":"a"}"#)) == nil)
    }

    @Test func keysAreLabelsAndTextIsBounded() {
        let key = RustCoreClient.steeringDecisionKey(run: 17, requestID: "s1", version: 1, accept: true)
        #expect(key == "decide-17-s1-v1-accept")
        #expect(RustCoreClient.steeringDecisionKey(run: 17, requestID: "s/1 x", version: 1, accept: false) == "decide-17-s1x-v1-reject")
        #expect(PendingSteer.fits("Include keyboard checks") && !PendingSteer.fits("  ") && !PendingSteer.fits("a\0b"))
        #expect(!PendingSteer.fits(String(repeating: "é", count: 1025)))
    }
}

/// P11 fixtures: quota view decoding, unknown resets, local countdown and the saved policy key.
@Suite struct QuotaFixtureTests {
    @Test func viewDecodesAndUnknownResetsStayUnknown() throws {
        let view = try RPC.decoder().decode(CoreIPC.QuotaView.self, from: Data(#"""
        {"id":17,"status":"running","max_wait_seconds":18000,"active":true,
         "observations":[{"provider":"agy","role":"worker","task_id":null,"observed_at":1797178700,"reset_at":1797180500},
                         {"provider":"codex","role":"reviewer","task_id":null,"observed_at":1797178700,"reset_at":null}],
         "waits":[{"wait_id":"w1","task_id":"b","role":"worker","provider":"agy","state":"waiting","observed_at":1797178700,"reset_at":1797180500,"remaining_retries":1}]}
        """#.utf8))
        #expect(view.active && view.maxWaitSeconds == 18000 && view.waits.first?.isOpen == true)
        #expect(view.observations.last?.resetAt == nil)
        #expect(QuotaText.subject(role: "worker", task: "b") == "tác vụ b" && QuotaText.subject(role: "reviewer", task: nil) == "reviewer")
        #expect(QuotaText.state("interrupted").contains("không hẹn giờ"))
        let closed = try RPC.decoder().decode(CoreIPC.QuotaView.self, from: Data(#"{"id":17,"status":"cancelled","max_wait_seconds":15,"active":false,"observations":[],"waits":[]}"#.utf8))
        #expect(QuotaFixtureTests.describes(closed).contains("không còn chạy"))
    }

    static func describes(_ q: CoreIPC.QuotaView) -> String {
        switch (q.maxWaitSeconds, q.active) {
        case (0, _): "off"
        case (_, true): "active"
        default: "run không còn chạy"
        }
    }

    @Test func countdownUsesTheAbsoluteResetAndSurvivesClockChanges() {
        let reset: Int64 = 1_797_180_500
        #expect(QuotaText.countdown(to: reset, now: Date(timeIntervalSince1970: 1_797_180_500 - 3723)) == "còn 1:02:03")
        #expect(QuotaText.countdown(to: reset, now: Date(timeIntervalSince1970: 1_797_180_500 - 65)) == "còn 1:05")
        // A clock set forward past the reset shows no countdown; Core alone decides the retry.
        #expect(QuotaText.countdown(to: reset, now: Date(timeIntervalSince1970: 1_797_180_500 + 3600)) == nil)
        #expect(QuotaText.countdown(to: reset, now: Date(timeIntervalSince1970: 1_797_180_500)) == nil)
        #expect(QuotaText.limit(0) == "tắt" && QuotaText.limit(18000) == "tối đa 5 giờ" && QuotaText.limit(15) == "tối đa 1 phút")
    }

    @Test func onePolicyKeyPerRunAndValue() {
        let keys = QuotaPolicyKeys(home: "/private/tmp/quota-" + UUID().uuidString)
        #expect(keys.pending(for: 17) == nil)
        let first = keys.reserve(run: 17, maxWaitSeconds: 18000)
        #expect(keys.reserve(run: 17, maxWaitSeconds: 18000) == first && keys.pending(for: 17) == first)
        // Another value gets its own key, so an older uncertain value is never resent as the newer one.
        let changed = keys.reserve(run: 17, maxWaitSeconds: 0)
        #expect(changed.key != first.key && keys.pending(for: 17)?.maxWaitSeconds == 0)
        #expect(changed.key.utf8.count <= 80 && changed.key.hasPrefix("quota-17-"))
        keys.forget(17)
        #expect(keys.pending(for: 17) == nil)
    }

    @Test func olderCoresOfferNoQuotaPolicy() throws {
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":["v1.recover"]}"#.utf8))
        #expect(!health.supports("v1.quota") && !health.supports("v1.set_quota_policy"))
    }
}

/// P12 shapes without a Core: summaries carry no private values, and older Cores offer nothing.
struct ToolFixtureTests {
    @Test func viewDecodesBlockedAdaptersAndMissingDeclarations() throws {
        let view = try RPC.decoder().decode(CoreIPC.ToolsView.self, from: Data(#"""
        {"id":17,"status":"running","enabled":true,"registry":"ok","discovered":{"mcp":null,"plugins":null,"sources":null},
         "adapters":[{"adapter":"docs-local","operation":"search","state":"blocked","eligible":false},
                     {"adapter":"wiki","operation":"find","state":"unavailable","eligible":false,"transport":"plugin_json",
                      "access":"read_only","sha256":"\#(String(repeating: "a", count: 64))","adapter_digest":"\#(String(repeating: "b", count: 64))","arguments":["q"]}],
         "requests":[{"request_id":"t1","version":1,"adapter":"docs-local","operation":"search","transport":"mcp_stdio","state":"unknown"}]}
        """#.utf8))
        #expect(view.adapters.map(\.state) == ["blocked", "unavailable"] && view.adapters[0].sha256 == nil)
        #expect(view.discovered?.mcpNames == [] && view.requests[0].state == "unknown" && !view.requests[0].isOpen)
        #expect(ToolText.state("unknown").contains("không chạy lại") && ToolText.adapter("unavailable").contains("sandbox"))
        let gate = try RPC.decoder().decode(CoreIPC.Gate.self, from: Data(#"""
        {"kind":"tool","request_id":"t1","version":1,"adapter":"docs-local","operation":"search","transport":"mcp_stdio"}
        """#.utf8))
        #expect(gate.isTool && gate.requestId == "t1" && gate.adapter == "docs-local" && gate.toolResults == nil)
    }

    @Test func olderCoresOfferNoLocalTools() throws {
        let decode = { (methods: String) in
            try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":[\#(methods)]}"#.utf8))
        }
        #expect(!RustCoreClient.supportsLocalTools(try decode(#""v1.quota""#)))
        #expect(!RustCoreClient.supportsLocalTools(try decode(#""v1.tools","v1.tool_request""#)))
        #expect(RustCoreClient.supportsLocalTools(try decode(#""v1.tools","v1.tool_request","v1.decide_tool""#)))
    }

    @Test func theJobCarriesTheFlagOnlyWhenOn() throws {
        let team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex),
                    CoreIPC.Agent(name: "W", role: .worker, provider: .claude),
                    CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
        let project = URL(filePath: NSTemporaryDirectory())
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let off = String(decoding: try encoder.encode(CoreIPC.Job(key: "k", project: project, goal: "g", team: team,
                                                                  mode: .live, interactive: true)), as: UTF8.self)
        let on = String(decoding: try encoder.encode(CoreIPC.Job(key: "k", project: project, goal: "g", team: team,
                                                                 mode: .live, interactive: true, localTools: true)), as: UTF8.self)
        #expect(!off.contains("local_tools") && on.contains(#""local_tools":true"#))
        #expect(throws: IPCError.self) { try CoreIPC.Job(key: "k", project: project, goal: "g", team: team, mode: .rehearse,
                                                         interactive: true, localTools: true) }
        #expect(throws: IPCError.self) { try CoreIPC.Job(key: "k", project: project, goal: "g", team: team, mode: .live,
                                                         localTools: true) }
        var draft = RunDraft(goal: "g", preset: "p", team: team, mode: .rehearse, localTools: true)
        #expect(draft.problems.contains { $0.contains("công cụ cục bộ") })
        draft.localTools = false
        #expect(!draft.problems.contains { $0.contains("công cụ cục bộ") })
    }

    @Test func timelineTextNeverCarriesPrivateValues() throws {
        let items = try RPC.decoder().decode([CoreIPC.TimelineItem].self, from: Data(#"""
        [{"seq":5,"at":1797240000,"phase":"plan","agent":"Core","kind":"tool_requested","data":{"request_id":"t1","version":1,"adapter":"docs-local","operation":"search","transport":"mcp_stdio","state":"pending"}},
         {"seq":6,"at":1797240001,"phase":"plan","agent":"Core","kind":"tool_decided","data":{"request_id":"t1","version":1,"decision":"expired"}},
         {"seq":7,"at":1797240002,"phase":"plan","agent":"Core","kind":"tool_finished","data":{"request_id":"t2","version":2,"state":"failed"}}]
        """#.utf8))
        #expect(items.map(\.text) == ["Lead xin tra cứu bằng docs-local · search (t1)",
                                      "t1 hết hạn: công cụ hoặc tệp đầu vào đã đổi, Core không chạy",
                                      "t2: lỗi, không có kết quả dùng được"])
        #expect(items.map(\.category) == [.attention, .attention, .error])
    }
}

/// P13 decoding, flags and wording, without a Core.
struct ReplanFixtureTests {
    static let preview = #"""
    {"id":4,"request_id":"r1","version":1,"state":"pending","kind":"replan","reason":"Separate modules",
     "base_graph_version":1,"proposed_graph_version":2,"base_digest":"aa","request_digest":"bb","proposal_digest":"cc",
     "before":[{"id":"a","worker":"Backend","task":"Implement a","writes":["a.js"],"depends_on":[]},
               {"id":"b","worker":"Frontend","task":"Implement b","writes":["b.js","d.js"],"depends_on":["a"]},
               {"id":"c","worker":"Backend","task":"Implement c","writes":["c.js"],"depends_on":["b"]}],
     "before_edges":[{"from":"a","to":"b"},{"from":"b","to":"c"}],"before_executor_overrides":{},
     "retained":["a"],"requires_new_run":false,
     "tasks":[{"id":"a","worker":"Backend","task":"Implement a","writes":["a.js"],"depends_on":[]},
              {"id":"b1","worker":"Frontend","task":"Implement b1","writes":["b.js"],"depends_on":["a"]},
              {"id":"b2","worker":"Frontend","task":"Implement b2","writes":["d.js"],"depends_on":["b1"]},
              {"id":"c","worker":"Backend","task":"Implement c","writes":["c.js"],"depends_on":["b2"]}],
     "after_edges":[{"from":"a","to":"b1"},{"from":"b1","to":"b2"},{"from":"b2","to":"c"}],
     "executor_overrides":{"b2":"Backend"},"remaining_waves":[["b1"],["b2"],["c"]],
     "added":["b1","b2"],"changed":["c"],"invalidated":["b","c"],"replaced":{"b":["b1","b2"]}}
    """#

    @Test func previewDecodesEveryDiffField() throws {
        let view = try RPC.decoder().decode(CoreIPC.ReplanView.self, from: Data(Self.preview.utf8))
        #expect(view.isOpen && view.applicable && view.removed == ["b"] && view.replaced?["b"] == ["b1", "b2"])
        #expect(view.afterEdges?.count == 3 && view.executorOverrides?["b2"] == "Backend" && view.remainingWaves?.count == 3)
        #expect(view.baseGraphVersion == 1 && view.proposedGraphVersion == 2 && view.retained == ["a"])
        // A queued request has no preview; a new-run proposal cannot be applied.
        let queued = try RPC.decoder().decode(CoreIPC.ReplanView.self, from: Data(#"{"id":4,"request_id":"r2","version":2,"state":"queued"}"#.utf8))
        #expect(queued.isOpen && !queued.applicable && queued.before == nil)
        let escalation = try RPC.decoder().decode(CoreIPC.ReplanView.self, from: Data(#"""
        {"id":4,"request_id":"r1","version":1,"state":"pending","kind":"replan","reason":"Needs a new test","base_graph_version":1,
         "proposed_graph_version":2,"base_digest":"a","request_digest":"b","proposal_digest":"c","before":[],"before_edges":[],
         "before_executor_overrides":{},"retained":[],"requires_new_run":true}
        """#.utf8))
        #expect(!escalation.applicable && escalation.requiresNewRun == true)
        let expired = try RPC.decoder().decode(CoreIPC.ReplanView.self, from: Data(#"{"id":4,"request_id":"r1","version":1,"state":"expired","reason":"invalid_or_unavailable"}"#.utf8))
        #expect(!expired.isOpen && ReplanText.expiry(expired.reason)?.contains("hợp lệ") == true)
        let gate = try RPC.decoder().decode(CoreIPC.Gate.self, from: Data(#"{"kind":"replan","request_id":"r1","version":1}"#.utf8))
        #expect(gate.isReplan && !gate.isTool && gate.requestId == "r1" && gate.version == 1)
        let card = try RPC.decoder().decode(CoreIPC.AgentCard.self, from: Data(#"""
        {"card_id":"worker:b1:v2","role":"worker","task_id":"b1","owner":"Frontend","executor":"Frontend","status":"queued",
         "wave":2,"depends_on":["a"],"reused":false,"first_seq":40,"attempts":[],"graph_version":2,"replaces":["b"]}
        """#.utf8))
        #expect(card.graphVersion == 2 && card.replaces == ["b"] && card.replacedBy == nil)
    }

    @Test func olderCoresOfferNoStructuralReplans() throws {
        let decode = { (methods: String) in
            try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":[\#(methods)]}"#.utf8))
        }
        #expect(!RustCoreClient.supportsStructuralReplans(try decode(#""v1.steer""#)))
        #expect(!RustCoreClient.supportsStructuralReplans(try decode(#""v1.propose_replan","v1.replan""#)))
        #expect(RustCoreClient.supportsStructuralReplans(try decode(#""v1.propose_replan","v1.replan","v1.decide_replan""#)))
        // Without the field, the snapshot and graph read as a run that did not opt in.
        let graph = try RPC.decoder().decode(CoreIPC.Graph.self, from: Data(#"{"id":1,"status":"running","attempt":1,"tasks":[],"shared_files":{}}"#.utf8))
        #expect(graph.graphVersion == nil)
    }

    @Test func theJobCarriesTheFlagOnlyForInteractiveCoordination() throws {
        let team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex),
                    CoreIPC.Agent(name: "W", role: .worker, provider: .claude),
                    CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
        let project = URL(filePath: NSTemporaryDirectory())
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let job = { (on: Bool, mode: CoreIPC.Mode, interactive: Bool) in
            try CoreIPC.Job(key: "k", project: project, goal: "g", team: team, mode: mode, interactive: interactive,
                            structuralReplans: on)
        }
        let off = String(decoding: try encoder.encode(try job(false, .coordinate(test: "t.js"), true)), as: UTF8.self)
        let on = String(decoding: try encoder.encode(try job(true, .coordinate(test: "t.js"), true)), as: UTF8.self)
        #expect(!off.contains("structural_replans") && on.contains(#""structural_replans":true"#))
        #expect(throws: IPCError.self) { try job(true, .develop(test: "t.js"), true) }
        #expect(throws: IPCError.self) { try job(true, .coordinate(test: "t.js"), false) }
        var draft = RunDraft(goal: "g", preset: "p", team: team, mode: .develop, test: "t.js")
        draft.structuralReplans = true
        #expect(draft.problems.contains { $0.contains("cấu trúc") })
        draft.mode = .coordinate
        #expect(!draft.problems.contains { $0.contains("cấu trúc") })
        #expect(RustCoreClient.fitsReplanText("Split b") && !RustCoreClient.fitsReplanText("  \n")
                && !RustCoreClient.fitsReplanText(String(repeating: "é", count: 1025)))
    }

    @Test func keysAreSavedBeforeSendingAndReusedOnlyForTheSamePayload() {
        let keys = ReplanKeys(home: "/private/tmp/replan-keys-" + UUID().uuidString)
        let first = keys.reserveProposal(run: 3, text: "Split b")
        #expect(keys.pending(for: 3, proposal: true) == first)
        #expect(keys.reserveProposal(run: 3, text: "Split b").key == first.key)
        let other = keys.reserveProposal(run: 3, text: "Merge b")
        #expect(other.key != first.key)
        let decision = keys.reserveDecision(run: 3, requestId: "r1", version: 1, decision: .reject)
        #expect(keys.reserveDecision(run: 3, requestId: "r1", version: 1, decision: .reject).key == decision.key)
        #expect(keys.reserveDecision(run: 3, requestId: "r1", version: 1, decision: .accept).key != decision.key)
        // A proposal and a decision use separate slots and distinct keys.
        #expect(keys.pending(for: 3, proposal: true)?.text == "Merge b")
        keys.forget(3, proposal: true)
        keys.forget(3, proposal: false)
        #expect(keys.pending(for: 3, proposal: true) == nil && keys.pending(for: 3, proposal: false) == nil)
    }

    @Test func timelineTextCarriesIDsAndCountsOnly() throws {
        let items = try RPC.decoder().decode([CoreIPC.TimelineItem].self, from: Data(#"""
        [{"seq":5,"at":1797240000,"phase":"execute","agent":"Human","kind":"replan_requested","data":{"request_id":"r1","version":1}},
         {"seq":6,"at":1797240001,"phase":"execute","agent":"Lead","kind":"replan_proposed","data":{"request_id":"r1","version":1,"base_graph_version":1,"proposed_graph_version":2,"added":["b1","b2"],"changed":["c"],"invalidated":["b","c"],"retained":["a"],"task_count":4}},
         {"seq":7,"at":1797240002,"phase":"execute","agent":"Human","kind":"replan_applied","data":{"request_id":"r1","version":1,"graph_version":2,"replaced":{"b":["b1","b2"]},"added":["b1","b2"]}},
         {"seq":8,"at":1797240003,"phase":"execute","agent":"Human","kind":"replan_rejected","data":{"request_id":"r2","version":2,"graph_version":2}},
         {"seq":9,"at":1797240004,"phase":"execute","agent":"Core","kind":"replan_expired","data":{"request_id":"r3","version":2,"graph_version":2}}]
        """#.utf8))
        #expect(items.map(\.text) == ["Bạn đề xuất đổi cấu trúc đồ thị (r1)",
                                      "Đề xuất r1 chờ duyệt: đồ thị v1 → v2 · 4 tác vụ · thêm 2, đổi 1, làm lại 2",
                                      "Bạn chấp nhận r1: đồ thị v2",
                                      "Bạn từ chối r2, giữ đồ thị v2",
                                      "r3 hết hạn, giữ đồ thị v2"])
        #expect(items.map(\.category) == [.command, .plan, .approval, .approval, .attention])
    }
}

/// P14 decoding, flags and keys, without a Core.
struct MemoryFixtureTests {
    @Test func notesAndBudgetsDecode() throws {
        let page = try RPC.decoder().decode(CoreIPC.MemoryPage.self, from: Data(#"""
        {"project":"/private/tmp/demo","items":[{"id":3,"version":2,"body":"Dùng cart 🧭","digest":"\#(String(repeating: "a", count: 64))","origin_run":17,"updated_at":1797240000},
         {"id":1,"version":1,"body":"x","digest":"\#(String(repeating: "b", count: 64))","origin_run":null,"updated_at":1797230000}],"has_more":true,"next_before":1}
        """#.utf8))
        #expect(page.items.map(\.id) == [3, 1] && page.items[0].originRun == 17 && page.items[1].originRun == nil && page.nextBefore == 1)
        #expect(page.items[0].ref == CoreIPC.NoteRef(id: 3, version: 2, digest: String(repeating: "a", count: 64)))
        let ready = try RPC.decoder().decode(CoreIPC.ContextBudget.self, from: Data(#"""
        {"id":17,"seq":42,"phase":"plan","message_id":4,"status":"ready","provider":"agy","lead_notes":[],"limit_bytes":262144,"prompt_bytes":3200,"serialized_bytes":3260,
         "sections":{"transport":60,"history":600,"policy":400,"scoped_inputs":1000,"task_and_goal":1200,"notes":0},"included_note_ids":[],"included_message_ids":[2,3],
         "omitted":[{"message_id":1,"reason":"history_bytes"},{"note_id":5,"reason":"byte_limit"}],"estimated_tokens":800,"estimator":"utf8_bytes_div_4_ceiling"}
        """#.utf8))
        #expect(ready.orderedSections.map(\.name) == ["policy", "scoped_inputs", "task_and_goal", "notes", "history", "transport"])
        #expect(ready.orderedSections.map(\.bytes).reduce(0, +) == ready.serializedBytes)
        #expect(ready.omitted?.map(\.reason) == ["history_bytes", "byte_limit"] && ready.omitted?[1].noteId == 5)
        let blocked = try RPC.decoder().decode(CoreIPC.ContextBudget.self, from: Data(#"{"id":17,"lead_notes":[{"id":1,"version":1,"digest":"\#(String(repeating: "c", count: 64))"}],"status":"selection_changed","seq":50,"phase":"plan","message_id":null}"#.utf8))
        #expect(blocked.promptBytes == nil && blocked.leadNotes.count == 1 && MemoryText.status(blocked.status) == "Ghi chú đã chọn đã đổi")
        let none = try RPC.decoder().decode(CoreIPC.ContextBudget.self, from: Data(#"{"id":2,"lead_notes":[],"status":"unavailable"}"#.utf8))
        #expect(none.orderedSections.isEmpty && MemoryText.omission("pair_limit").contains("12"))
    }

    @Test func olderCoresOfferNoMemory() throws {
        let decode = { (methods: String) in
            try RPC.decoder().decode(CoreIPC.Health.self, from: Data(#"{"protocol":1,"pid":2,"running":0,"version":"0.1.0","methods":[\#(methods)]}"#.utf8))
        }
        #expect(!RustCoreClient.supportsMemory(try decode(#""v1.memory","v1.save_note","v1.forget_note""#)))
        #expect(RustCoreClient.supportsMemory(try decode(#""v1.memory","v1.save_note","v1.forget_note","v1.context_budget""#)))
    }

    @Test func theJobCarriesExactReferencesOnlyWhenChosen() throws {
        let team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex),
                    CoreIPC.Agent(name: "W", role: .worker, provider: .claude),
                    CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
        let project = URL(filePath: NSTemporaryDirectory())
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let ref = { (id: Int64) in CoreIPC.NoteRef(id: id, version: 1, digest: String(repeating: "d", count: 64)) }
        let job = { (refs: [CoreIPC.NoteRef], mode: CoreIPC.Mode) in
            try CoreIPC.Job(key: "k", project: project, goal: "g", team: team, mode: mode, interactive: true, leadNotes: refs)
        }
        let off = String(decoding: try encoder.encode(try job([], .live)), as: UTF8.self)
        let on = String(decoding: try encoder.encode(try job([ref(2), ref(1)], .live)), as: UTF8.self)
        #expect(!off.contains("lead_notes"))
        let object = try JSONSerialization.jsonObject(with: Data(on.utf8)) as? [String: Any]
        let refs = object?["lead_notes"] as? [[String: Any]]
        #expect(refs?.map { $0["id"] as? Int } == [2, 1] && refs?.allSatisfy { Set($0.keys) == ["id", "version", "digest"] } == true)
        #expect(throws: IPCError.self) { try job([ref(1)], .rehearse) }
        #expect(throws: IPCError.self) { try job([ref(1), ref(1)], .live) }
        #expect(throws: IPCError.self) { try job((1...9).map(ref), .live) }
        var draft = RunDraft(goal: "g", preset: "p", team: team, mode: .rehearse)
        #expect(draft.leadNotes.isEmpty)
        draft.leadNotes = [ref(1)]
        #expect(draft.problems.contains { $0.contains("ghi chú") })
        draft.mode = .live
        #expect(!draft.problems.contains { $0.contains("ghi chú") })
    }

    @Test func keysAreSavedPerProjectAndReusedOnlyForTheSameCommand() {
        let keys = NoteKeys(home: "/private/tmp/note-keys-" + UUID().uuidString)
        let save = keys.reserve(.save, project: "/a/demo", body: "x", originRun: 3)
        #expect(keys.reserve(.save, project: "/a/demo", body: "x", originRun: 3).key == save.key)
        #expect(keys.pending(for: "/b/demo") == nil)
        let changed = keys.reserve(.save, project: "/a/demo", body: "x", originRun: nil)
        #expect(changed.key != save.key && keys.pending(for: "/a/demo") == changed)
        keys.forget("/a/demo")
        #expect(keys.pending(for: "/a/demo") == nil)
        #expect(RustCoreClient.fitsNote("🌱") && !RustCoreClient.fitsNote(String(repeating: "🌱", count: 513)) && !RustCoreClient.fitsNote(" "))
        #expect(MemoryText.credentialWarning("password=hunter2") != nil && MemoryText.credentialWarning("Dùng cart cho giỏ hàng") == nil)
    }
}
