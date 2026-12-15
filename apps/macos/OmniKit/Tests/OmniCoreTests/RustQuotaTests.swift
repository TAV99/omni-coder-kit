import Foundation
import Testing
@testable import OmniCore

/// P11 against a disposable Core whose CLI doubles report a structured quota reset a few seconds ahead.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustQuotaTests {
    typealias Fixture = RustSteeringTests.Fixture
    typealias Latest = RustSteeringTests.Latest

    /// Frontend on AGY with no fallback worker, so only the quota wait can resume task b.
    func team() -> [CoreIPC.Agent] {
        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        return [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), backend, frontend,
                CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
    }

    func open(_ client: RustCoreClient, _ f: Fixture, runID: Int64? = nil) async throws -> (RustSession, Latest, Task<Void, Never>) {
        if runID == nil { try await client.saveTeam("Team", team: team()) }
        let s = try RustSession(client: client, project: f.project, preset: "Team", team: team(),
                                mode: .coordinate(test: "test.js"), runID: runID)
        let latest = Latest()
        let reader = Task { for await e in s.events { if case .desktop(let st, _) = e.payload { await latest.set(st) } } }
        return (s, latest, reader)
    }

    func until(_ s: RustSession, _ latest: Latest, seconds: Int = 25, _ ok: (DesktopState) -> Bool) async throws -> DesktopState {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try? await s.refresh()
            if let state = await latest.state, ok(state) { return state }
            try await Task.sleep(for: .milliseconds(40))
        }
        let last = await latest.state
        Issue.record("Timed out: status \(last?.status ?? "none"), quota \(String(describing: last?.quota))")
        throw IPCError.invalidResponse
    }

    func reset(in seconds: Int64) -> Int64 { Int64(Date().timeIntervalSince1970) + seconds }

    @Test func workerWaitsForTheReportedResetAndRetriesOnce() async throws {
        let f = try Fixture()
        let client = try await f.start()
        #expect(client.health.supports("v1.quota") && client.health.supports("v1.set_quota_policy"))
        let (s, latest, reader) = try await open(client, f)
        defer { reader.cancel() }
        let at = reset(in: 4)
        let runID = try await s.createRun(goal: "p11-worker \(at)", presetID: "Team", mode: .real)
        let id = try #require(Int64(runID))
        let plan = try await until(s, latest) { $0.gate?.kind == "plan" && $0.quota != nil }
        // Every new run starts off.
        #expect(plan.quota?.maxWaitSeconds == 0 && plan.quota?.active == false && plan.canSetQuotaPolicy)
        // A replayed older receipt never reapplies its policy.
        #expect(try await client.setQuotaPolicy(id, key: "older", maxWaitSeconds: 15).replayed == false)
        _ = try await client.setQuotaPolicy(id, key: "newer", maxWaitSeconds: 0)
        #expect(try await client.setQuotaPolicy(id, key: "older", maxWaitSeconds: 15).replayed)
        await #expect(throws: (any Error).self) { try await client.setQuotaPolicy(id, key: "older", maxWaitSeconds: 14) }
        #expect(try await client.quota(id).maxWaitSeconds == 0)
        try await s.setQuotaPolicy(runID: runID, maxWaitSeconds: 15)
        let on = try await until(s, latest) { $0.quota?.maxWaitSeconds == 15 }
        #expect(on.quota?.active == true && on.pendingQuota == nil && client.quotaPolicyKeys.pending(for: id) == nil)
        // A second window reads the same policy.
        let (other, otherLatest, otherReader) = try await open(try await RustCoreClient.connect(home: f.home), f, runID: id)
        defer { otherReader.cancel() }
        _ = try await until(other, otherLatest) { $0.quota?.maxWaitSeconds == 15 }
        try await s.submitPlan(runID: runID, version: 1)
        let waiting = try await until(s, latest) { $0.quota?.waits.first?.state == "waiting" }
        let wait = try #require(waiting.quota?.waits.first)
        #expect(wait.provider == "agy" && wait.role == "worker" && wait.taskId == "b")
        #expect(wait.resetAt == at && wait.remainingRetries == 1)
        let done = try await until(s, latest, seconds: 40) { $0.status == "awaiting_human" }
        let closed = try #require(done.quota?.waits.first)
        #expect(closed.state == "resumed" && closed.remainingRetries == 0 && done.quota?.waits.count == 1)
        #expect(Int64(Date().timeIntervalSince1970) >= at)
        let graph = try await client.graph(id)
        #expect(graph.tasks.first { $0.id == "a" }?.taskAttempt == 1 && graph.tasks.first { $0.id == "b" }?.taskAttempt == 2)
        let words = try await client.timeline(id, after: 0, through: try await client.snapshot(id).throughSeq).items.map(\.text).joined()
        #expect(words.contains("Core thử lại Antigravity CLI một lần cho tác vụ b") && !words.contains("RESOURCE_EXHAUSTED"))
        // Closed: the configured value stays as history, but nothing is active.
        #expect(done.quota?.maxWaitSeconds == 15 && done.quota?.active == false)
        await #expect(throws: CoreError.self) { try await s.setQuotaPolicy(runID: runID, maxWaitSeconds: 0) }
        await f.stop()
    }

    @Test func pauseDisableCancelAndRestartNeverStartATimer() async throws {
        let f = try Fixture()
        var client = try await f.start()
        let (s, latest, reader) = try await open(client, f)
        defer { reader.cancel() }
        let at = reset(in: 4)
        let runID = try await s.createRun(goal: "p11-worker \(at)", presetID: "Team", mode: .real)
        let id = try #require(Int64(runID))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" && $0.quota != nil }
        try await s.setQuotaPolicy(runID: runID, maxWaitSeconds: 15)
        try await s.submitPlan(runID: runID, version: 1)
        _ = try await until(s, latest) { $0.quota?.waits.first?.state == "waiting" }
        try await s.controlRun(runID: runID, action: .pause)
        // Paused past the reset: Core holds the retry.
        while Int64(Date().timeIntervalSince1970) <= at + 1 { try await Task.sleep(for: .milliseconds(100)) }
        let paused = try await until(s, latest) { $0.status == "paused" }
        #expect(paused.quota?.waits.first?.state == "waiting" && paused.quota?.active == true)
        #expect(try await client.graph(id).tasks.first { $0.id == "b" }?.taskAttempt == 1)
        // Disable while paused, then cancel: no new provider call.
        try await s.setQuotaPolicy(runID: runID, maxWaitSeconds: 0)
        let off = try await until(s, latest) { $0.quota?.maxWaitSeconds == 0 }
        #expect(off.quota?.active == false)
        try await s.controlRun(runID: runID, action: .cancel)
        let cancelled = try await until(s, latest) { $0.status == "cancelled" }
        #expect(cancelled.quota?.waits.allSatisfy { !$0.isOpen } == true)
        #expect(try await client.graph(id).tasks.first { $0.id == "b" }?.taskAttempt == 1)

        // Second run: Core stops during the wait. The wait is history; nothing restarts by itself.
        let second = try await s.createRun(goal: "p11-worker \(reset(in: 4))", presetID: "Team", mode: .real)
        let sid = try #require(Int64(second))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" && $0.quota != nil }
        try await s.setQuotaPolicy(runID: second, maxWaitSeconds: 15)
        try await s.submitPlan(runID: second, version: 1)
        _ = try await until(s, latest) { $0.quota?.waits.first?.state == "waiting" }
        await f.stop()
        client = try await f.start()
        let stopped = try await until(s, latest) { $0.status == "interrupted" && $0.quota?.waits.first?.state == "interrupted" }
        #expect(stopped.quota?.active == false && stopped.quota?.maxWaitSeconds == 15)
        // Explicit recovery: the child starts with waiting off.
        try #require(stopped.sessionRecovery?.isAvailable == true)
        let child = try await s.recoverSession(runID: second)
        let fresh = try await until(s, latest) { $0.run.id == child && $0.quota != nil }
        #expect(fresh.quota?.maxWaitSeconds == 0 && fresh.quota?.waits.isEmpty == true && fresh.pendingQuota == nil)
        try await s.controlRun(runID: child, action: .cancel)
        #expect(sid > id)
        await f.stop()
    }
}
