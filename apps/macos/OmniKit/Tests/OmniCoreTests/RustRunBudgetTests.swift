import Foundation
import Testing
@testable import OmniCore

/// Run budget against the real Core with the reviewed P15 CLI doubles and the synthetic two-module
/// project. Every provider is an offline fixture; nothing leaves the private home. Stops at human review.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustRunBudgetTests {
    private func budgeted(_ base: CoreIPC.ExecutionPolicy = CoreIPC.ExecutionPolicy(), calls: Int, retries: Int) -> CoreIPC.ExecutionPolicy {
        var policy = base
        policy.runBudget = CoreIPC.RunBudget(maxCalls: calls, maxAutoRetries: retries)
        return policy
    }

    private func tools() throws -> CoreIPC.ExecutionPolicy {
        try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, WorkerFixtures.object("worker-tools.json"))
    }

    /// Creates the run the way New Run does, then approves it through the session's checks.
    private func start(_ f: P15Fixture, _ client: RustCoreClient, goal: String, policy: CoreIPC.ExecutionPolicy,
                       team: [CoreIPC.Agent]? = nil) async throws -> (RustSession, Int64) {
        let team = team ?? f.team
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: team)
        var draft = RunDraft(goal: goal, preset: "Team", team: team, mode: .coordinate, test: "test.js")
        draft.executionPolicy = policy
        let id = try #require(Int64(try await session.createRun(draft)))
        let gate = try await f.gate(client, id, "plan")
        #expect(policy.matchesReview(gate.executionPolicy))
        #expect(gate.executionPolicy?.runBudget == policy.runBudget)
        try await session.refresh()
        return (session, id)
    }

    private func budget(_ client: RustCoreClient, _ id: Int64) async throws -> CoreIPC.RunBudgetUsage {
        let report = try await client.executionReport(id)
        #expect(!report.runBudgetMalformed)
        return try #require(report.runBudget)
    }

    @Test func connectionAdvertisesV1Bounds() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let support = client.workerSupport
        #expect(support.runBudget && support.budgetCallsRange == 1...1024 && support.budgetRetriesRange == 0...1024)
        // Core rejects what the app also rejects, before any provider starts.
        for bad in [CoreIPC.RunBudget(maxCalls: 0, maxAutoRetries: 0), CoreIPC.RunBudget(maxCalls: 1025, maxAutoRetries: 0)] {
            #expect(!support.issues(budgeted(calls: bad.maxCalls, retries: bad.maxAutoRetries)).isEmpty)
            #expect(throws: IPCError.self) {
                _ = try CoreIPC.Job(key: "bad", project: f.project, goal: "sum", team: f.team, mode: .coordinate(test: "test.js"),
                                      interactive: true, executionPolicy: budgeted(calls: bad.maxCalls, retries: bad.maxAutoRetries))
            }
        }
        #expect(f.launches(".codex") == 0)
        await f.stop()
    }

    /// W5, two parallel isolated editors, four calls each, no fallback: 1 plan + 4 + 4 + 1 review = 10.
    @Test func w5RunUsesExactlyTheReviewedTen() async throws {
        let f = try P15Fixture()
        f.team[2].fallbackWorkers = nil
        let client = try await f.launch()
        let before = try f.tree(f.project)
        let (session, id) = try await start(f, client, goal: "w5-claude", policy: budgeted(try tools(), calls: 10, retries: 0))
        #expect(try await budget(client, id) == CoreIPC.RunBudgetUsage(callsReserved: 1, remainingCalls: 9, autoRetriesReserved: 0, remainingAutoRetries: 0))
        try await session.approvePlan(runID: String(id))
        try await f.status(client, id, "awaiting_human")
        let report = try await client.executionReport(id)
        #expect(report.runBudget == CoreIPC.RunBudgetUsage(callsReserved: 10, remainingCalls: 0, autoRetriesReserved: 0, remainingAutoRetries: 0))
        #expect(report.byTask.map(\.totals.calls) == [4, 4] && report.totals.calls == 10)
        let events = try await f.events(client, id)
        #expect(P15Fixture.count(events, "plan_approved") == 1 && P15Fixture.count(events, "replan_requested") == 0)
        // A normal restart keeps the counters exactly.
        await f.interrupt()
        let again = try await f.launch()
        #expect(try await again.executionReport(id).runBudget == report.runBudget)
        #expect(try f.tree(f.project) == before)
        await f.stop()
    }

    /// The same W5 case with nine calls: both editors finish, the reviewer is refused before dispatch.
    @Test func w5RunStopsTheReviewerAtNine() async throws {
        let f = try P15Fixture()
        f.team[2].fallbackWorkers = nil
        let client = try await f.launch()
        let (session, id) = try await start(f, client, goal: "w5-claude", policy: budgeted(try tools(), calls: 9, retries: 0))
        try await session.approvePlan(runID: String(id))
        let run = try await f.status(client, id, "failed")
        #expect(run.errorCode == "run_call_limit")
        #expect(ExecutionText.failure(run.errorCode)?.contains("tổng lượt gọi") == true)
        let report = try await client.executionReport(id)
        #expect(report.runBudget?.callsReserved == 9 && report.runBudget?.remainingCalls == 0)
        #expect(report.totals.blocked == 1)
        let events = try await f.events(client, id)
        #expect(P15Fixture.count(events, "task_completed") == 2)
        #expect(P15Fixture.count(events, "replan_requested") == 0)
        #expect(WorkerText.policyRefusals.contains(run.errorCode ?? "") && WorkerText.limitRefusals.contains(run.errorCode ?? ""))
        await f.stop()
    }

    /// Standard `sum` with Backend as task B's fallback and zero retries: no replan, A kept.
    @Test func zeroRetriesStopsBeforeReplanAndKeepsTheSibling() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let (session, id) = try await start(f, client, goal: "sum", policy: budgeted(calls: 6, retries: 0))
        try await session.approvePlan(runID: String(id))
        let run = try await f.status(client, id, "failed")
        #expect(run.errorCode == "auto_retry_limit")
        #expect(run.executionPolicy?.runBudget == CoreIPC.RunBudget(maxCalls: 6, maxAutoRetries: 0))
        let report = try await client.executionReport(id)
        #expect(report.runBudget == CoreIPC.RunBudgetUsage(callsReserved: 3, remainingCalls: 3, autoRetriesReserved: 0, remainingAutoRetries: 0))
        let events = try await f.events(client, id)
        #expect(P15Fixture.count(events, "task_completed") == 1)
        #expect(P15Fixture.count(events, "replan_requested") == 0)
        #expect(events.contains { $0.kind == "task_completed" && $0.message.contains("\"a\"") })

        // An explicit retry is a new run with fresh counters and the very same limits.
        try await session.refresh()
        #expect(client.workerSupport.issues(try #require(run.executionPolicy), team: run.team).isEmpty)
        let child = try #require(Int64(try await session.retryRun(runID: String(id), shareHandoff: false)))
        #expect(child != id)
        let gate = try await f.gate(client, child, "plan")
        #expect(gate.executionPolicy?.runBudget == run.executionPolicy?.runBudget)
        let fresh = try await budget(client, child)
        // The child restored the reviewed plan without a Lead call, so its own counter is still empty.
        #expect(P15Fixture.count(try await f.events(client, child), "plan_restored") == 1)
        #expect(fresh == CoreIPC.RunBudgetUsage(callsReserved: 0, remainingCalls: 6, autoRetriesReserved: 0, remainingAutoRetries: 0))
        #expect(try await budget(client, id) == report.runBudget)
        try await f.cancel(client, child)
        await f.stop()
    }

    /// The same `sum` case with one retry: one replan, A runs once, B twice, six calls in all.
    @Test func oneRetryAllowsExactlyOneReplan() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let (session, id) = try await start(f, client, goal: "sum", policy: budgeted(calls: 6, retries: 1))
        try await session.approvePlan(runID: String(id))
        try await f.status(client, id, "awaiting_human")
        let report = try await client.executionReport(id)
        #expect(report.runBudget == CoreIPC.RunBudgetUsage(callsReserved: 6, remainingCalls: 0, autoRetriesReserved: 1, remainingAutoRetries: 0))
        #expect(report.totals.calls == 6)
        #expect(Dictionary(uniqueKeysWithValues: report.byTask.map { ($0.task, $0.totals.calls) }) == ["a": 1, "b": 2])
        #expect(P15Fixture.count(try await f.events(client, id), "replan_requested") == 1)
        await f.stop()
    }

    /// Key replay returns the same run; a different budget under the same key is refused; a lost reply
    /// is resent with the original key, so no second run and no fresh counters appear.
    @Test func keyReplayNeverAllocatesFreshCounters() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let policy = budgeted(calls: 6, retries: 1)
        let job = try CoreIPC.Job(key: "replay", project: f.project, goal: "sum", team: f.team, mode: .coordinate(test: "test.js"),
                                  interactive: true, executionPolicy: policy)
        let first = try await client.start(job)
        _ = try await f.gate(client, first.id, "plan")
        let again = try await client.start(job)
        #expect(again.id == first.id && again.replayed)
        let changed = try CoreIPC.Job(key: "replay", project: f.project, goal: "sum", team: f.team, mode: .coordinate(test: "test.js"),
                                      interactive: true, executionPolicy: budgeted(calls: 7, retries: 1))
        do {
            _ = try await client.start(changed)
            Issue.record("Core reused a key for a different budget")
        } catch IPCError.remote { }
        #expect(try await budget(client, first.id).callsReserved == 1)
        #expect(try await client.history().count == 1)
        #expect(f.launches(".codex") == 1)
        try await f.cancel(client, first.id)
        await f.stop()
    }

    @Test @MainActor func routingPreservesZeroRetriesThroughPlanApprovalGate() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        try await client.saveTeam("Team", team: f.team)
        let session = DiscoverySession(client: client, project: f.project.path, pollInterval: .milliseconds(40))
        _ = try #require(await session.openThread(provider: .codex))
        try #require(await session.sendText("Plan the sum"))
        _ = try await session.waitUntilSettled()
        try #require(await session.editDesign(CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is three")))
        try #require(await session.decideDesign(digest: try #require(session.snapshot?.design?.digest), decision: .approve))
        let policy = budgeted(calls: 10, retries: 0)
        // One rule per worker, as in Core's contract case: the P15 Lead double plans a task for each.
        let rules = [CoreIPC.TeamRouteRule(specialty: "API", prefer: ["Backend"]),
                     CoreIPC.TeamRouteRule(specialty: "Web", prefer: ["Frontend"])]
        let before = f.launches(".codex")
        try #require(await session.routeTeam(preset: "Team", test: "test.js", routing: rules, executionPolicy: policy))
        let assembly = try #require(session.snapshot?.assembly)
        #expect(Set(assembly.team.filter { $0.role == .worker }.map(\.name)) == ["Backend", "Frontend"])
        #expect(policy.matchesReview(assembly.executionPolicy))
        #expect(f.launches(".codex") == before)
        let id = try #require(await session.startPlan(assemblyDigest: assembly.digest))
        let gate = try await f.gate(client, id, "plan")
        #expect(policy.matchesReview(gate.executionPolicy))
        #expect(try await budget(client, id).remainingAutoRetries == 0)
        try await f.cancel(client, id)
        await f.stop()
    }

    /// Two windows on one gate, and Team Review → design_start_plan with the budget in the digest.
    @Test @MainActor func reviewedAssemblyCarriesTheBudgetIntoThePlan() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let other = try await RustCoreClient.connect(home: f.state)
        try await client.saveTeam("Team", team: f.team)
        let project = f.project.path
        let a = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let b = DiscoverySession(client: other, project: project, pollInterval: .milliseconds(40))
        let thread = try #require(await a.openThread(provider: .codex)).thread
        try #require(await a.sendText("Plan the sum"))
        _ = try await a.waitUntilSettled()
        try #require(await a.editDesign(CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is three")))
        try #require(await a.decideDesign(digest: try #require(a.snapshot?.design?.digest), decision: .approve))
        let workers = ["Backend", "Frontend"]
        var policy = budgeted(CoreIPC.ExecutionPolicy(maxParallel: 2, workerContext: .task), calls: 1, retries: 0)
        try #require(await a.proposeTeam(preset: "Team", test: "test.js", workers: workers, executionPolicy: policy))
        let old = try #require(a.snapshot?.assembly)
        #expect(old.executionPolicy?.runBudget == policy.runBudget)
        await b.selectThread(thread)
        #expect(b.snapshot?.assembly?.digest == old.digest)
        policy.runBudget?.maxCalls = 2
        try #require(await a.proposeTeam(preset: "Team", test: "test.js", workers: workers, executionPolicy: policy))
        let current = try #require(a.snapshot?.assembly)
        #expect(current.digest != old.digest && current.executionPolicy?.runBudget?.maxCalls == 2)
        // The stale window cannot start the old budget.
        #expect(await b.startPlan(assemblyDigest: old.digest) == nil)
        let id = try #require(await a.startPlan(assemblyDigest: current.digest))
        let gate = try await f.gate(client, id, "plan")
        #expect(gate.executionPolicy?.runBudget == CoreIPC.RunBudget(maxCalls: 2, maxAutoRetries: 0))
        #expect(try await client.history().count == 1)
        // Both windows see the same gate; only one approval reaches Core.
        let s1 = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        let s2 = try RustSession(client: other, project: f.project, preset: "Team", team: f.team)
        try await s1.attach(runID: id)
        try await s2.attach(runID: id)
        try await s1.approvePlan(runID: String(id))
        do {
            try await s2.approvePlan(runID: String(id))
            Issue.record("Core accepted a stale plan approval")
        } catch IPCError.remote { }
        let run = try await f.status(client, id, "failed")
        #expect(run.errorCode == "run_call_limit")
        // Planning took one call; the two parallel editors compete for the last one.
        #expect(try await budget(client, id).callsReserved == 2)
        #expect(f.launches(".claude") + f.launches(".gemini") == 1)
        await f.stop()
    }

}
