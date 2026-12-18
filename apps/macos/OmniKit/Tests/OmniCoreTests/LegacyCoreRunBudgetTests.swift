import Foundation
import Testing
@testable import OmniCore

/// An older Core (for example the I6 build) has no run budget. Legacy drafts stay usable and no
/// budgeted write leaves the app. Kept outside the contract runner's `Rust…Tests` filter, which treats
/// a skipped case as a failure: set OMNI_RUN_BUDGET_LEGACY_CORE to that binary to run it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil
                        && ProcessInfo.processInfo.environment["OMNI_RUN_BUDGET_LEGACY_CORE"] != nil))
struct LegacyCoreRunBudgetTests {
    private func budgeted(calls: Int, retries: Int) -> CoreIPC.ExecutionPolicy {
        CoreIPC.ExecutionPolicy(runBudget: CoreIPC.RunBudget(maxCalls: calls, maxAutoRetries: retries))
    }

    @Test func legacyCoreKeepsDraftsUsableAndReceivesNoBudget() async throws {
        let f = try P15Fixture()
        let legacy = URL(filePath: ProcessInfo.processInfo.environment["OMNI_RUN_BUDGET_LEGACY_CORE"]!)
        let client = try await f.launch(binary: legacy)
        #expect(client.health.runBudgetCapabilities == nil && !client.workerSupport.runBudget)
        let session = try RustSession(client: client, project: f.project, preset: "Team", team: f.team)
        var draft = RunDraft(goal: "sum", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        draft.executionPolicy = budgeted(calls: 10, retries: 0)
        do {
            _ = try await session.createRun(draft)
            Issue.record("A budgeted run was sent to a Core without run budgets")
        } catch CoreError.invalidState(let message) {
            #expect(message.contains("10 lượt gọi, 0 lần tự thử lại"))
        }
        #expect(try await client.history().isEmpty && f.launches(".codex") == 0)
        // The old Core itself also refuses the field before any provider starts.
        let raw = try CoreIPC.Job(key: "raw", project: f.project, goal: "sum", team: f.team, mode: .coordinate(test: "test.js"),
                                  interactive: true, executionPolicy: budgeted(calls: 10, retries: 0))
        do {
            _ = try await client.start(raw)
            Issue.record("The legacy Core accepted run_budget")
        } catch IPCError.remote { }
        #expect(f.launches(".codex") == 0)
        // The same draft without a budget runs as before.
        draft.executionPolicy = CoreIPC.ExecutionPolicy(maxParallel: 2)
        let id = try #require(Int64(try await session.createRun(draft)))
        _ = try await f.gate(client, id, "plan")
        #expect(try await client.executionReport(id).runBudget == nil)
        try await f.cancel(client, id)
        await f.stop()
    }
}
