import Foundation
import Testing
@testable import OmniCore

/// P13 against a disposable Core whose CLIs are the compiled offline doubles. No provider is called.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustReplanTests {
    typealias Fixture = RustSteeringTests.Fixture
    typealias Latest = RustSteeringTests.Latest

    /// Adds c.js and d.js, and a test that needs all four modules, as Core's own P13 tests do.
    func prepare(_ f: Fixture) throws {
        let files = ["c.js": "// original", "d.js": "// original",
                     "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js')+require('./c.js')+require('./d.js'),10));"]
        for (path, content) in files { try Data(content.utf8).write(to: f.project.appendingPathComponent(path)) }
        for args in [["add", "."], ["commit", "-q", "--no-gpg-sign", "-m", "p13"]] {
            let git = Process()
            git.executableURL = URL(filePath: "/usr/bin/git")
            git.arguments = ["-C", f.project.path] + args
            git.environment = ["HOME": f.tmp.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
            git.standardOutput = FileHandle.nullDevice
            git.standardError = FileHandle.nullDevice
            try git.run()
            while git.isRunning { usleep(10_000) }
        }
    }

    func team() -> [CoreIPC.Agent] {
        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        backend.editFiles = ["c.js"]
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.editFiles = ["d.js"]
        frontend.fallbackWorkers = ["Backend"]
        return [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), backend, frontend,
                CoreIPC.Agent(name: "Review", role: .reviewer, provider: .codex)]
    }

    func draft(_ goal: String, structural: Bool = true) -> RunDraft {
        var draft = RunDraft(goal: goal, preset: "Replan", team: team(), mode: .coordinate, test: "test.js")
        draft.structuralReplans = structural
        return draft
    }

    func session(_ client: RustCoreClient, _ f: Fixture, runID: Int64? = nil) async throws -> (RustSession, Latest, Task<Void, Never>) {
        if runID == nil { try await client.saveTeam("Replan", team: team()) }
        let s = try RustSession(client: client, project: f.project, preset: "Replan", team: try await client.team("Replan"),
                                mode: .coordinate(test: "test.js"), runID: runID)
        let latest = Latest()
        let reader = Task {
            for await event in s.events { if case .desktop(let state, _) = event.payload { await latest.set(state) } }
        }
        return (s, latest, reader)
    }

    func until(_ s: RustSession, _ latest: Latest, seconds: Int = 30, _ ok: (DesktopState) -> Bool) async throws -> DesktopState {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try? await s.refresh()
            if let state = await latest.state, ok(state) { return state }
            try await Task.sleep(for: .milliseconds(40))
        }
        let last = await latest.state
        Issue.record("Timed out: status \(last?.status ?? "none"), gate \(last?.gate?.kind ?? "none"), replans \(last?.replans.map(\.state) ?? [])")
        throw IPCError.invalidResponse
    }

    /// Starts a structural run, approves the first plan and waits until a request may be sent.
    func started(_ s: RustSession, _ latest: Latest, goal: String, wait: Bool = true) async throws -> (String, Int64) {
        let runID = try await s.createRun(draft(goal))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" }
        try await s.submitPlan(runID: runID, version: 1)
        if wait { _ = try await until(s, latest) { $0.canProposeReplan } }
        return (runID, try #require(Int64(runID)))
    }

    func card(_ state: DesktopState, _ task: String) -> CoreIPC.AgentCard? {
        state.agents?.cards.last { $0.taskId == task }
    }

    @Test func splitThenSecondChangeWithLostRepliesAndStaleVersions() async throws {
        let f = try Fixture()
        try prepare(f)
        let client = try await f.start()
        #expect(client.supportsStructuralReplans)
        let (s, latest, reader) = try await session(client, f)
        defer { reader.cancel() }
        let (runID, id) = try await started(s, latest, goal: "p13-restart")
        #expect(try await client.snapshot(id).run.structuralReplans == true)

        // A request whose reply was lost: the key was saved first, so the person resends the same text.
        let keys = client.replanKeys
        let saved = keys.reserveProposal(run: id, text: "private direction")
        let first = try await client.proposeReplan(id, key: saved.key, text: "private direction")
        #expect(first.requestId == "r1" && !first.replayed)
        let unknown = try await until(s, latest) { $0.pendingReplanProposal?.problem != nil }
        #expect(!unknown.canProposeReplan)
        let resent = try await s.proposeReplan(runID: runID, text: "private direction")
        #expect(resent.replayed && resent.requestId == "r1" && keys.pending(for: id, proposal: true) == nil)
        // A conflicting payload under the same key is refused by Core; steering shares the one slot.
        await #expect(throws: (any Error).self) { try await client.proposeReplan(id, key: saved.key, text: "other") }
        await #expect(throws: (any Error).self) { try await client.steer(id, key: "other", taskID: "c", text: "changed") }

        let gated = try await until(s, latest) { $0.gate?.isReplan == true && $0.replans.first?.state == "pending" }
        let view = try #require(gated.replans.first)
        #expect(gated.gate?.requestId == "r1" && gated.gate?.version == 1 && gated.replanAuthors["r1"] == "Human")
        #expect(view.retained == ["a"] && view.replaced?["b"] == ["b1", "b2"] && view.invalidated == ["b", "c"])
        #expect(view.applicable && view.proposedGraphVersion == 2 && gated.replanSeqs["r1"] != nil)
        // Stale versions and unknown requests are refused before sending.
        await #expect(throws: CoreError.self) { try await s.decideReplan(runID: runID, requestID: "r1", version: 2, decision: .accept) }
        await #expect(throws: CoreError.self) { try await s.decideReplan(runID: runID, requestID: "r2", version: 1, decision: .accept) }
        let accepted = try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .accept)
        #expect(accepted.graphVersion == 2 && !accepted.replayed)
        await #expect(throws: CoreError.self) { try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .reject) }

        // Graph, snapshot and cards refresh together; the replaced card stays as history.
        let applied = try await until(s, latest) { $0.graph?.graphVersion == 2 && $0.canProposeReplan }
        #expect(applied.replans.first?.state == "applied")
        let old = try #require(card(applied, "b"))
        #expect(old.status == "replaced" && old.replacedBy == ["b1", "b2"] && old.cardId == "worker:b")
        let successor = try #require(card(applied, "b1"))
        #expect(successor.cardId == "worker:b1:v2" && successor.graphVersion == 2 && successor.replaces == ["b"])

        // A second change works from version 2; an older version is stale.
        let second = try await s.proposeReplan(runID: runID, text: "replace-last")
        #expect(second.requestId == "r2")
        let next = try await until(s, latest) { $0.gate?.isReplan == true && $0.gate?.requestId == "r2" }
        #expect(next.gate?.version == 2 && next.replans.map(\.requestId) == ["r1", "r2"])
        #expect(next.replans.last?.retained == ["a", "b1"])
        await #expect(throws: CoreError.self) { try await s.decideReplan(runID: runID, requestID: "r2", version: 1, decision: .accept) }
        #expect(try await s.decideReplan(runID: runID, requestID: "r2", version: 2, decision: .accept).graphVersion == 3)
        let done = try await until(s, latest, seconds: 40) { $0.status == "awaiting_human" && $0.graph?.graphVersion == 3 }
        #expect(!done.canProposeReplan && done.graph?.nodes.contains { $0.id == "c2" } == true)
        #expect(card(done, "c2")?.cardId == "worker:c2:v3" && card(done, "c2")?.replaces == ["c"])
        #expect(card(done, "c")?.replacedBy == ["c2"])
        // The private text never reaches Core's public history.
        let timeline = try await client.timeline(id, after: 0, through: try await client.snapshot(id).throughSeq)
        let words = timeline.items.map(\.text).joined()
        #expect(!words.contains("private direction") && words.contains("Bạn chấp nhận r2: đồ thị v3"))
        await f.stop()
    }

    @Test func newRunProposalRejectedOnlyWhileRunningAndInvalidOneExpires() async throws {
        let f = try Fixture()
        try prepare(f)
        let client = try await f.start()
        let (s, latest, reader) = try await session(client, f)
        defer { reader.cancel() }
        let (runID, id) = try await started(s, latest, goal: "p13-deny")
        try await s.proposeReplan(runID: runID, text: "new-file")
        let gated = try await until(s, latest) { $0.gate?.isReplan == true && $0.replans.first?.state == "pending" }
        let view = try #require(gated.replans.first)
        #expect(view.requiresNewRun == true && !view.applicable && view.tasks == nil)
        await #expect(throws: CoreError.self) { try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .accept) }
        // Paused runs take no decision.
        try await s.controlRun(runID: runID, action: .pause)
        _ = try await until(s, latest) { $0.status == "paused" }
        await #expect(throws: CoreError.self) { try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .reject) }
        try await s.controlRun(runID: runID, action: .resume)
        _ = try await until(s, latest) { $0.status == "running" }
        #expect(try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .reject).graphVersion == 1)
        let after = try await until(s, latest, seconds: 40) { $0.status == "awaiting_human" }
        #expect(after.replans.first?.state == "rejected" && after.graph?.graphVersion == 1)
        #expect(after.graph?.nodes.contains { $0.id == "b" } == true)
        #expect(try await client.replan(id, requestId: "r1").state == "rejected")
        await f.stop()

        let g = try Fixture()
        try prepare(g)
        let other = try await g.start()
        let (t, latestT, readerT) = try await session(other, g)
        defer { readerT.cancel() }
        let (second, _) = try await started(t, latestT, goal: "p13-deny")
        try await t.proposeReplan(runID: second, text: "invalid-plan")
        let expired = try await until(t, latestT) { $0.replans.first?.state == "expired" }
        #expect(expired.gate?.isReplan != true && ReplanText.expiry(expired.replans.first?.reason) != nil)
        await #expect(throws: CoreError.self) { try await t.decideReplan(runID: second, requestID: "r1", version: 1, decision: .reject) }
        await g.stop()
    }

    @Test func restartAfterAndBeforeApproval() async throws {
        // After approval: the reply was lost, the app restarts and resends the saved decision.
        let f = try Fixture()
        try prepare(f)
        var client = try await f.start()
        let (s, latest, reader) = try await session(client, f)
        let (runID, id) = try await started(s, latest, goal: "p13-restart")
        try await s.proposeReplan(runID: runID, text: "split")
        _ = try await until(s, latest) { $0.gate?.isReplan == true && $0.replans.first?.state == "pending" }
        let command = client.replanKeys.reserveDecision(run: id, requestId: "r1", version: 1, decision: .accept)
        #expect(try await client.decideReplan(id, requestId: "r1", version: 1, key: command.key, decision: .accept).graphVersion == 2)
        reader.cancel()
        await f.stop()
        client = try await f.start()
        #expect(try await client.graph(id).graphVersion == 2)
        let (again, latestAgain, readerAgain) = try await session(client, f, runID: id)
        defer { readerAgain.cancel() }
        let unknown = try await until(again, latestAgain) { $0.pendingReplanDecision?.problem != nil }
        #expect(unknown.pendingReplanDecision?.key == command.key)
        // A different choice cannot replace the unknown one.
        await #expect(throws: CoreError.self) { try await again.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .reject) }
        #expect(try await again.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .accept).replayed)
        let settled = try await until(again, latestAgain) { $0.pendingReplanDecision == nil && $0.replans.first?.state == "applied" }
        #expect(settled.gate == nil)
        #expect(try await client.recoveryStatus(id).pendingGate == nil)
        await f.stop()

        // Before approval: the open gate does not survive; the request reads as expired.
        let g = try Fixture()
        try prepare(g)
        var other = try await g.start()
        let (t, latestT, readerT) = try await session(other, g)
        defer { readerT.cancel() }
        let (second, sid) = try await started(t, latestT, goal: "p13-restart")
        try await t.proposeReplan(runID: second, text: "split")
        _ = try await until(t, latestT) { $0.gate?.isReplan == true }
        await g.stop()
        other = try await g.start()
        let stopped = try await until(t, latestT) { $0.status == "interrupted" && $0.replans.first?.state == "expired" }
        #expect(stopped.gate == nil && stopped.graph?.graphVersion == 1)
        await #expect(throws: (any Error).self) { try await t.decideReplan(runID: second, requestID: "r1", version: 1, decision: .accept) }
        #expect(try await other.recoveryStatus(sid).pendingGate == "replan")
        await g.stop()
    }

    @Test func leadSuggestionAfterQuotaRecovery() async throws {
        let f = try Fixture()
        try prepare(f)
        let client = try await f.start()
        let (s, latest, reader) = try await session(client, f)
        defer { reader.cancel() }
        let (runID, _) = try await started(s, latest, goal: "p13-auto", wait: false)
        // The Lead's recovery reply suggests a structural change; it opens the same reviewed flow.
        let gated = try await until(s, latest, seconds: 40) { $0.gate?.isReplan == true && $0.replans.first?.state == "pending" }
        #expect(gated.replanAuthors["r1"] != "Human" && gated.replans.first?.replaced?["b"] == ["b1", "b2"])
        #expect(try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .accept).graphVersion == 2)
        let done = try await until(s, latest, seconds: 40) { $0.status == "awaiting_human" }
        #expect(done.graph?.graphVersion == 2 && card(done, "b2")?.executor == "Backend")
        #expect(card(done, "b")?.status == "replaced")
        await f.stop()
    }

    @Test func unavailableWithoutOptInAndCancellationExpiresTheRequest() async throws {
        let f = try Fixture()
        try prepare(f)
        let client = try await f.start()
        let (s, latest, reader) = try await session(client, f)
        defer { reader.cancel() }
        // Without the opt-in Core offers nothing and the app sends nothing.
        let plain = try await s.createRun(draft("p13-deny", structural: false))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" }
        try await s.submitPlan(runID: plain, version: 1)
        let running = try await until(s, latest) { !$0.turns.isEmpty }
        #expect(!running.structuralReplans && !running.canProposeReplan)
        await #expect(throws: CoreError.self) { try await s.proposeReplan(runID: plain, text: "split") }
        try await s.controlRun(runID: plain, action: .cancel)
        _ = try await until(s, latest) { $0.status == "cancelled" }

        let (runID, id) = try await started(s, latest, goal: "p13-deny")
        try await s.proposeReplan(runID: runID, text: "split")
        _ = try await until(s, latest) { $0.gate?.isReplan == true }
        try await s.controlRun(runID: runID, action: .cancel)
        let closed = try await until(s, latest) { $0.status == "cancelled" && $0.replans.first?.state == "expired" }
        #expect(closed.gate == nil && !closed.canProposeReplan)
        await #expect(throws: (any Error).self) { try await s.decideReplan(runID: runID, requestID: "r1", version: 1, decision: .accept) }
        #expect(try await client.replan(id, requestId: "r1").state == "expired")
        await f.stop()
    }
}
