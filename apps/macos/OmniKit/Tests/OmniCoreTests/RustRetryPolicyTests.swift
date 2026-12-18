import Foundation
import Testing
@testable import OmniCore

/// Lead P0: an explicit desktop retry keeps the execution policy the person reviewed.
/// Real release Core, P15Fixture and CLI doubles; run with a private OMNI_CONTRACT_NATIVE.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustRetryPolicyTests {
    enum Stop: CaseIterable { case byteRefusal, cancelled }

    /// A coordinated parent with the full policy, stopped either by the worker byte limit after
    /// approval or by cancellation at its first plan.
    private func stoppedParent(_ f: P15Fixture, _ stop: Stop, key: String = "parent") async throws -> (RustCoreClient, CoreIPC.Run) {
        f.team[1].editFiles = ["c.js"]
        f.team[2].provider = .claude
        try Data(("// BASE_C " + String(repeating: "x", count: 4096)).utf8).write(to: f.project.appendingPathComponent("c.js"))
        var draft = RunDraft(goal: "execution-split", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        if stop == .byteRefusal { draft.goal += " " + String(repeating: "ệ", count: 850) }
        draft.executionPolicy = .init(order: .criticalPath, maxParallel: 2, providerLimits: ["claude": 2], workerContext: .task,
                                      maxWorkerBytes: stop == .byteRefusal ? 1024 : 65536, workspace: .gitWorktree)
        let client = try await f.launch()
        let id = try await f.start(client, draft.job(key: key, project: f.project))
        if stop == .byteRefusal {
            try await f.approve(client, id)
        } else {
            _ = try await f.gate(client, id, "plan")
            try await f.cancel(client, id)
        }
        let run = try await f.status(client, id, stop == .byteRefusal ? "failed" : "cancelled")
        if stop == .byteRefusal { #expect(run.errorCode == "worker_context_limit") }
        #expect(run.executionPolicy == draft.executionPolicy)
        return (client, run)
    }

    /// The child waits at a fresh plan with the parent's policy, and no worker ran for it.
    private func expectReviewedChild(_ f: P15Fixture, _ client: RustCoreClient, child: Int64, of parent: CoreIPC.Run,
                                     launches: Int = 0) async throws {
        let gate = try await f.gate(client, child, "plan")
        let retried = try await client.run(child)
        #expect(retried.parent == parent.id)
        #expect(retried.executionPolicy == parent.executionPolicy)
        #expect(gate.executionPolicy == parent.executionPolicy)
        #expect(f.launches(".claude") == launches)
        try await f.cancel(client, child)
    }

    @Test(arguments: Stop.allCases)
    func desktopRetryKeepsThePolicy(_ stop: Stop) async throws {
        let f = try P15Fixture()
        let (client, parent) = try await stoppedParent(f, stop)
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        try await session.attach(runID: parent.id)
        let child = try #require(Int64(try await session.retryRun(runID: String(parent.id), shareHandoff: false)))
        try await expectReviewedChild(f, client, child: child, of: parent)
        await f.stop()
    }

    /// Control: Core binds the same policy to an explicitly resubmitted job.
    @Test(arguments: Stop.allCases)
    func explicitResubmissionControl(_ stop: Stop) async throws {
        let f = try P15Fixture()
        let (client, parent) = try await stoppedParent(f, stop)
        let job = try CoreIPC.Job(key: "child", project: f.project, goal: parent.goal, team: parent.team, mode: parent.mode,
                                  parent: parent.id, interactive: true, executionPolicy: parent.executionPolicy)
        try await expectReviewedChild(f, client, child: try await f.start(client, job), of: parent)
        await f.stop()
    }

    @Test func sharedHandoffKeepsThePolicy() async throws {
        let f = try P15Fixture()
        let (client, parent) = try await stoppedParent(f, .cancelled)
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        try await session.attach(runID: parent.id)
        let child = try #require(Int64(try await session.retryRun(runID: String(parent.id), shareHandoff: true)))
        #expect(try await client.run(child).shareHandoff == true)
        try await expectReviewedChild(f, client, child: child, of: parent)
        await f.stop()
    }

    /// The task-level retry falls back to a run retry, through the same job.
    @Test func taskRetryKeepsThePolicy() async throws {
        let f = try P15Fixture()
        let (client, parent) = try await stoppedParent(f, .byteRefusal)
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        try await session.attach(runID: parent.id)
        try await session.retryTask(taskID: "z", model: "retry-run", from: .scratch)
        let child = try #require(await session.displayedRunID.flatMap(Int64.init))
        #expect(child != parent.id)
        try await expectReviewedChild(f, client, child: child, of: parent)
        await f.stop()
    }

    @Test func interruptedParentKeepsThePolicy() async throws {
        let f = try P15Fixture()
        f.team[2].provider = .claude
        var draft = RunDraft(goal: "execution-split", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        draft.team[1].editFiles = ["c.js"]
        try Data("// BASE_C\n".utf8).write(to: f.project.appendingPathComponent("c.js"))
        draft.executionPolicy = .init(order: .criticalPath, maxParallel: 1, workerContext: .task, workspace: .gitWorktree)
        var client = try await f.launch()
        let id = try await f.start(client, draft.job(key: "parent", project: f.project))
        _ = try await f.gate(client, id, "plan")
        await f.interrupt()
        client = try await f.launch()
        let parent = try await f.status(client, id, "interrupted")
        // Core echoes an empty provider map; the policy is the same once normalized.
        #expect(parent.executionPolicy?.submitted == draft.executionPolicy?.submitted)
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: draft.team)
        try await session.attach(runID: id)
        let child = try #require(Int64(try await session.retryRun(runID: String(id), shareHandoff: false)))
        try await expectReviewedChild(f, client, child: child, of: parent)
        await f.stop()
    }

    /// A lost reply is resent by the person with the saved job: the same key and policy reach the same child.
    @Test func lostReplyReplaysTheSameChild() async throws {
        let f = try P15Fixture()
        let (client, parent) = try await stoppedParent(f, .byteRefusal)
        let job = try RustSession.retryJob(for: parent, key: "retry-lost", shareHandoff: false, questions: false,
                                           policy: client.supportsExecutionPolicy, worktrees: client.supportsTaskWorktrees)
        let child = try await f.start(client, job)
        let again = try await client.start(job)
        #expect(again.replayed && again.id == child)
        try await expectReviewedChild(f, client, child: child, of: parent)
        await f.stop()
    }

    /// A run that never had a policy is retried without one, as before.
    @Test func legacyRetryStaysPolicyFree() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let id = try await f.start(client, f.job("legacy", "sum"))
        _ = try await f.gate(client, id, "plan")
        try await f.cancel(client, id)
        let parent = try await f.status(client, id, "cancelled")
        #expect(parent.executionPolicy == nil)
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        try await session.attach(runID: id)
        let child = try #require(Int64(try await session.retryRun(runID: String(id), shareHandoff: false)))
        try await expectReviewedChild(f, client, child: child, of: parent)
        await f.stop()
    }
}
