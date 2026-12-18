import Foundation
import Testing
@testable import OmniCore

/// Offline integration coverage for scheduling, usage and worktree proposals.
/// Uses P15Fixture and CLI doubles. Run with a private OMNI_CONTRACT_NATIVE.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustExecutionTests {
    func split(_ f: P15Fixture) throws -> RunDraft {
        f.team[1].editFiles = ["c.js"]
        f.team[2].provider = .claude
        try Data(("// BASE_C " + String(repeating: "x", count: 4096)).utf8).write(to: f.project.appendingPathComponent("c.js"))
        return RunDraft(goal: "execution-split", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
    }

    @Test func planUsageAndDiff() async throws {
        let f = try P15Fixture()
        var draft = try split(f)
        draft.executionPolicy = .init(order: .criticalPath, maxParallel: 2, providerLimits: ["claude":2],
                                      workerContext: .task, maxWorkerBytes: 65536, workspace: .gitWorktree)
        let client = try await f.launch()
        #expect(client.supportsTaskWorktrees)
        let id = try await f.start(client, draft.job(key:"schedule",project:f.project))
        let gate = try await f.gate(client, id, "plan")
        #expect(gate.executionPolicy == draft.executionPolicy)
        let last = ProcessInfo.processInfo.environment["DEF_LAST"] ?? "tail"
        #expect(gate.waves?.map(\.tasks) == [["z"],["a",last]])
        let pending = try await client.taskWorkspaces(id)
        #expect(pending.enabled && pending.items.isEmpty)
        try await f.approve(client, id)
        let run = try await f.status(client, id, "awaiting_human")
        #expect(run.executionPolicy == draft.executionPolicy)
        let graph = try await client.graph(id)
        #expect(graph.waves == gate.waves)
        #expect(graph.tasks.first { $0.id == "z" }?.criticalDepth == 2)
        let report = try await client.executionReport(id)
        #expect(report.enabled)
        #expect(report.byRole["worker"]?.calls == 3)
        #expect(report.totals.removedContextBytes > 4096)
        #expect(report.byTask.map(\.task) == ["a",last,"z"].sorted())
        #expect(report.byTask.first { $0.task == last }?.totals.calls == 1)
        let proposals = try await client.taskWorkspaces(id)
        #expect(proposals.items.count == 3)
        let z = try #require(proposals.items.first { $0.taskId=="z" })
        #expect(z.files.first?.additions == 1)
        #expect(z.files.first?.deletions == 1)
        let diff = try await client.taskDiff(id, seq:z.seq, path:"a.js")
        #expect(diff.taskId == "z")
        let valid = diff.diff.contains("-// BASE_A") && diff.diff.contains("+module.exports=1;")
        #expect(valid)
        try Data("external change".utf8).write(to:f.project.appendingPathComponent("a.js"))
        do {
            _ = try await client.taskDiff(id,seq:z.seq,path:"a.js")
            Issue.record("Accepted a stale diff")
        } catch {}
        let preserved = try await client.taskWorkspaces(id)
        #expect(preserved == proposals)
        await f.stop()
    }

    @Test func byteRefusal() async throws {
        let f = try P15Fixture()
        var draft = try split(f)
        draft.goal += " " + String(repeating:"ệ",count:850)
        draft.executionPolicy = .init(maxWorkerBytes:1024)
        let client = try await f.launch()
        let id = try await f.start(client,draft.job(key:"blocked",project:f.project))
        try await f.approve(client,id)
        let run = try await f.status(client,id,"failed")
        #expect(run.errorCode == "worker_context_limit")
        #expect(ExecutionText.failure(run.errorCode) != nil)
        let report = try await client.executionReport(id)
        #expect(report.totals.blocked == 1)
        #expect(report.totals.calls == 1)
        #expect(f.launches(".claude") == 0)
        await f.stop()
    }

    @Test func legacyPolicyOff() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let id = try await f.start(client,f.job("legacy","sum"))
        let gate = try await f.gate(client,id,"plan")
        #expect(gate.executionPolicy == nil)
        let report = try await client.executionReport(id)
        #expect(!report.enabled)
        let workspaces = try await client.taskWorkspaces(id)
        #expect(!workspaces.enabled && workspaces.items.isEmpty)
        try await f.cancel(client,id)
        await f.stop()
    }

    @Test func quotaFallbackAndRestart() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        var draft = RunDraft(goal:"sum",preset:"Team",team:f.team,mode:.coordinate,test:"test.js")
        draft.executionPolicy = .init(order:.taskId,maxParallel:1,workspace:.gitWorktree)
        let id = try await f.start(client,draft.job(key:"quota",project:f.project))
        try await f.approve(client,id)
        _ = try await f.status(client,id,"awaiting_human")
        let report = try await client.executionReport(id)
        #expect(report.byProvider["agy"]?.errors == 1)
        #expect(report.byTask.first { $0.task == "b" }?.totals.calls == 2)
        let workspaces = try await client.taskWorkspaces(id)
        #expect(workspaces.items.count == 2)
        #expect(workspaces.items.last?.executor == "Backend")
        await f.interrupt()
        let again = try await f.launch()
        let restored = try await again.taskWorkspaces(id)
        #expect(restored == workspaces)
        let restoredReport = try await again.executionReport(id)
        #expect(report == restoredReport)
        await f.stop()
    }
}

extension RustExecutionTests {
    @Test func recoveryChildReusesTask() async throws {
        let f = try P15Fixture()
        var client = try await f.launch()
        let digest = try f.tree(f.project)
        var draft = RunDraft(goal:"sum",preset:"Team",team:f.team,mode:.coordinate,test:"test.js",manualRecovery:true)
        draft.executionPolicy = .init(maxParallel:1,workerContext:.task,workspace:.gitWorktree)
        let id = try await f.start(client,draft.job(key:"parent",project:f.project))
        try await f.approve(client,id)
        _ = try await f.gate(client,id,"recovery")
        let original = try await client.taskWorkspaces(id)
        await f.interrupt()
        client = try await f.launch()
        let child = try await client.recover(id,key:"child")
        let plan = try await f.gate(client,child.id,"plan")
        #expect(plan.executionPolicy?.usesWorktrees == true)
        try await f.approve(client,child.id)
        let gate = try await f.gate(client,child.id,"recovery")
        try await client.recover(child.id,gate:gate,worker:"Backend")
        _ = try await f.status(client,child.id,"awaiting_human")
        let report = try await client.executionReport(child.id)
        let items = try await client.taskWorkspaces(child.id).items
        #expect(items.count == 2)
        #expect(items.first?.reused == true)
        #expect(items.first?.resultTree == original.items.first?.resultTree)
        #expect(report.reusedTasks == 1)
        #expect(!report.byTask.contains { $0.task == "a" })
        #expect(f.launches(".claude") == 2)
        #expect(try f.tree(f.project) == digest)
        await f.stop()
    }

    struct WireReport: Decodable, Sendable {
        let byTask: [String: CoreIPC.UsageTotals]
    }

    @Test func directByTask() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        var draft = try split(f)
        draft.executionPolicy = .init(workerContext:.task,workspace:.gitWorktree)
        let id = try await f.start(client,draft.job(key:"raw",project:f.project))
        try await f.approve(client,id)
        _ = try await f.status(client,id,"awaiting_human")
        let direct: WireReport = try await client.call("v1.execution_report", ["id":id])
        let app = try await client.executionReport(id)
        let summed = Dictionary(uniqueKeysWithValues:app.byTask.map{ ($0.task,$0.totals) })
        let expectedID = ProcessInfo.processInfo.environment["DEF_LAST"] ?? "tail"
        #expect(summed[expectedID]?.calls == 1)
        #expect(direct.byTask == summed)
        await f.stop()
    }
}
