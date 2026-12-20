import Foundation
import Testing
@testable import OmniCore

/// I4B uses the production client and service. Only the CLIs and project are fixtures.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustWorkerExecutionTests {
    private func policy(_ name: String) throws -> CoreIPC.ExecutionPolicy {
        try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, WorkerFixtures.object(name + ".json"))
    }

    private func start(_ f: P15Fixture, _ client: RustCoreClient, _ goal: String,
                       _ policy: CoreIPC.ExecutionPolicy, key: String? = nil) async throws -> Int64 {
        var draft = RunDraft(goal: goal, preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        draft.executionPolicy = policy
        let id = try await f.start(client, draft.job(key: key ?? goal, project: f.project))
        let gate = try await f.gate(client, id, "plan")
        try #require(policy.matchesReview(gate.executionPolicy))
        try await client.approvePlan(id, version: gate.version)
        return id
    }

    private func review(_ f: P15Fixture, _ client: RustCoreClient, _ id: Int64) async throws -> [CoreIPC.Event] {
        let run = try await f.status(client, id, "awaiting_human")
        let events = try await f.events(client, id)
        #expect(P15Fixture.count(events, "plan_approved") == 1)
        #expect(P15Fixture.ordered(events, ["plan_approved", "tests_passed", "review_approved"]))
        #expect(try await client.executionReport(id).executionPolicy == run.executionPolicy)
        return events
    }

    @Test func isolatedTasksExposeSeparateProofsAndDiffs() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let before = try f.tree(f.project)
        let id = try await start(f, client, "sum", policy("isolated"))
        let events = try await review(f, client, id)
        #expect(events.allSatisfy { $0.artifactReceipt == nil })
        let view = try await client.taskWorkspaces(id)
        #expect(view.enabled && view.items.map(\.taskId).sorted() == ["a", "b"])
        #expect(Set(view.items.compactMap(\.isolationDigest)).count == 2)
        for item in view.items {
            #expect(item.isolationDigest?.count == 64)
            #expect(item.files.map(\.path) == [item.taskId + ".js"])
            let file = try #require(item.files.first)
            let diff = try await client.taskDiff(id, seq: item.seq, path: file.path)
            #expect(diff.taskId == item.taskId)
            let hasEdit = diff.diff.contains("module.exports")
            #expect(hasEdit)
        }
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }

    @Test func workerToolsCompleteOneReviewedPlanAcrossTwoSessions() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let before = try f.tree(f.project)
        let tools = try policy("worker-tools")
        var draft = RunDraft(goal: "w5-claude", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        draft.executionPolicy = tools
        let id = try await f.start(client, draft.job(key: "two-sessions", project: f.project))
        let gate = try await f.gate(client, id, "plan")
        let other = try await RustCoreClient.connect(home: f.state)
        #expect(try await other.snapshot(id).gate == gate)
        #expect(tools.matchesReview(gate.executionPolicy))
        let a = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        let b = try RustSession(client: other, project: f.project, preset: "Team", team: f.team)
        try await a.attach(runID: id)
        try await b.attach(runID: id)
        try await a.approvePlan(runID: String(id))
        do {
            try await b.approvePlan(runID: String(id))
            Issue.record("Core accepted a stale plan approval")
        } catch IPCError.remote { }
        _ = try await review(f, client, id)
        try await b.refresh()
        let report = try await other.executionReport(id)
        #expect(report.executionPolicy == gate.executionPolicy)
        #expect(report.byTask.map(\.task) == ["a", "b"])
        #expect(report.byTask.map(\.totals.calls) == [4, 4])
        #expect(try await other.history().count == 1)
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }

    @Test @MainActor func changedArtifactPolicyInvalidatesBothVersionAndDigest() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let other = try await RustCoreClient.connect(home: f.state)
        try await client.saveTeam("Team", team: f.team)
        // P15Fixture already uses /private/tmp. Foundation resolves it to the /tmp alias.
        let project = f.project.path
        let a = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let b = DiscoverySession(client: other, project: project, pollInterval: .milliseconds(40))
        let thread = try #require(await a.openThread(provider: .codex)).thread
        try #require(await a.sendText("Plan the sum"))
        _ = try await a.waitUntilSettled()
        try #require(await a.editDesign(CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is three")))
        let design = try #require(a.snapshot?.design?.digest)
        try #require(await a.decideDesign(digest: design, decision: .approve))
        let workers = ["Backend", "Frontend"]
        var tools = try policy("worker-tools")
        try #require(await a.proposeTeam(preset: "Team", test: "test.js", workers: workers, executionPolicy: tools))
        let old = try #require(a.snapshot?.assembly?.digest)
        await b.selectThread(thread)
        try #require(b.snapshot?.assembly?.digest == old)
        tools.workerArtifacts = true
        try #require(await a.proposeTeam(preset: "Team", test: "test.js", workers: workers, executionPolicy: tools))
        let current = try #require(a.snapshot)
        let newDigest = try #require(current.assembly?.digest)
        #expect(old != newDigest)
        #expect(await b.startPlan(assemblyDigest: old) == nil)
        // Isolate the digest check from stale-version rejection.
        do {
            _ = try await other.designStartPlan(thread: thread, version: current.version, key: "wrong-digest", digest: old)
            Issue.record("Core linked a run to an obsolete worker policy")
        } catch IPCError.remote { }
        #expect(try await client.history().isEmpty)
        let id = try #require(await a.startPlan(assemblyDigest: newDigest))
        let gate = try await f.gate(client, id, "plan")
        #expect(tools.matchesReview(gate.executionPolicy))
        #expect(try await client.history().count == 1)
        try await f.cancel(client, id)
        await f.stop()
    }

    @Test func toolDenialStopsWithoutAutomaticRetry() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let before = try f.tree(f.project)
        let id = try await start(f, client, "w5-read-denied", policy("worker-tools"))
        let run = try await f.status(client, id, "failed")
        #expect(run.errorCode == "worker_tool_denied")
        let report = try await client.executionReport(id)
        #expect(report.byTask.first { $0.task == "a" }?.totals.calls == 2)
        let events = try await f.events(client, id)
        #expect(P15Fixture.count(events, "turn_started") == 2)
        #expect(P15Fixture.count(events, "proposal") == 0)
        #expect(try await client.history().count == 1)
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }

    @Test func boundedWorkerContextReportsCompactionOnce() async throws {
        let f = try P15Fixture()
        let page = String(repeating: "đ\"\\é", count: 510)
        for name in ["a", "b"] {
            let text = "// BASE_\(name.uppercased())\n//PAGE_ONE_001\(page)PAGE_TWO_002\(page)"
            try Data(text.utf8).write(to: f.project.appendingPathComponent(name + ".js"))
        }
        let client = try await f.launch()
        let before = try f.tree(f.project)
        var tools = try policy("worker-tools")
        tools.workerTools?.maxCalls = 6
        let full = try await start(f, client, "w5-w6", tools, key: "full")
        _ = try await review(f, client, full)
        let baseline = try await client.executionReport(full)
        let agy = baseline.attempts.filter { $0.taskId == "b" }
        try #require(agy.count == 6)
        // Match the Rust transport test, including AGY's extra JSON escaping.
        let limit = agy[2].serializedBytes + 1300
        tools.maxWorkerBytes = limit
        let small = try await start(f, client, "w5-w6", tools, key: "small")
        _ = try await review(f, client, small)
        let report = try await client.executionReport(small)
        for task in ["a", "b"] {
            let rows = report.attempts.filter { $0.taskId == task }
            let original = baseline.attempts.filter { $0.taskId == task }
            try #require(rows.count == 6 && original.count == 6)
            #expect(rows.contains { $0.compaction != nil })
            for (row, raw) in zip(rows, original) {
                #expect(row.serializedBytes <= limit && row.inputBytes <= limit)
                if let c = row.compaction {
                    #expect(c.originalSerializedBytes == raw.serializedBytes && raw.serializedBytes > limit)
                    #expect(c.omittedBytes > 0 && !c.omittedOperations.isEmpty)
                    #expect(row.removedContextBytes == raw.inputBytes - row.inputBytes)
                } else {
                    #expect(row.inputBytes == raw.inputBytes)
                }
            }
        }
        #expect(report.attempts.reduce(CoreIPC.UsageTotals.zero) { $0.adding($1) } == report.totals)
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }

    @Test func privateArtifactReceiptsSurviveReconnection() async throws {
        let f = try P15Fixture()
        for name in ["a", "b"] {
            let text = "// BASE_\(name.uppercased())\n//PRIVATE_PADDING" + String(repeating: "đ", count: 110_000) + "\n"
            try Data(text.utf8).write(to: f.project.appendingPathComponent(name + ".js"))
        }
        let client = try await f.launch()
        let before = try f.tree(f.project)
        let id = try await start(f, client, "w5-w7-large", policy("worker-artifacts"))
        let events = try await review(f, client, id)
        let safe = events.allSatisfy { $0.message.utf8.count <= 65_536 && !$0.message.contains("PRIVATE_PADDING") }
        #expect(safe)
        let rows = events.filter { $0.kind == "proposal" || $0.kind == "task_completed" }
        #expect(P15Fixture.count(rows, "proposal") == 2)
        #expect(P15Fixture.count(rows, "task_completed") == 2)
        let receipts = rows.compactMap(\.artifactReceipt)
        try #require(receipts.count == 4)
        #expect(receipts.allSatisfy { $0.bytes > 200_000 && $0.sha256.count == 64 })
        let manifest = try await client.changes(id)
        await f.interrupt()
        let again = try await f.launch()
        #expect(try await again.run(id).status == "awaiting_human")
        let replay = try await f.events(again, id)
        #expect(replay.compactMap(\.artifactReceipt) == receipts)
        #expect(try await again.changes(id).digest == manifest.digest)
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustDefaultEditingTests {
    @Test func newSwiftRunNeedsNoPolicyOrVersionFlags() async throws {
        let f = try P15Fixture()
        let client = try await f.launch(legacy: false)
        let before = try f.tree(f.project)
        let draft = RunDraft(goal: "w5-claude", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        let id = try await f.start(client, draft.job(key: "default-policy", project: f.project))
        let gate = try await f.gate(client, id, "plan")
        let policy = try #require(gate.executionPolicy)
        #expect(policy.isIsolated && policy.workerArtifacts == true)
        #expect(policy.workerTools?.versions["claude"] == "offline 1.0")
        try await client.approvePlan(id, version: gate.version)
        try await f.status(client, id, "awaiting_human")
        let view = try await client.taskWorkspaces(id)
        #expect(view.items.count == 2 && view.items.allSatisfy { $0.isolationDigest != nil })
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }
}
