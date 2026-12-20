import Foundation
import Testing
@testable import OmniCore

/// P10 against a disposable Core whose CLIs are the compiled offline doubles. No provider is called.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustSteeringTests {
    /// The newest desktop state the session published.
    actor Latest {
        var state: DesktopState?
        func set(_ s: DesktopState) { state = s }
    }

    final class Fixture: @unchecked Sendable {
        let root: URL, tmp: URL, home: URL, project: URL
        var service: Process?

        init() throws {
            root = URL(filePath: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]!)
            tmp = URL(filePath: "/private/tmp").appendingPathComponent("steer-" + UUID().uuidString)
            home = tmp.appendingPathComponent("state")
            project = tmp.appendingPathComponent("project")
            let fm = FileManager.default
            let bin = tmp.appendingPathComponent(".local/bin")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try fm.createDirectory(at: project, withIntermediateDirectories: false)
            let cc = Process()
            cc.executableURL = URL(filePath: "/usr/bin/cc")
            cc.arguments = [root.appendingPathComponent("tests/fixtures/recovery.c").path, "-o", bin.appendingPathComponent("codex").path]
            try cc.run()
            while cc.isRunning { usleep(10_000) }
            guard cc.terminationStatus == 0 else { throw IPCError.invalidRequest }
            for name in ["agy", "claude"] {
                try fm.copyItem(at: bin.appendingPathComponent("codex"), to: bin.appendingPathComponent(name))
            }
            let files = ["a.js": "// BASE_A", "b.js": "// BASE_B",
                "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));"]
            for (path, content) in files { try Data(content.utf8).write(to: project.appendingPathComponent(path)) }
            for args in [["init", "-q"], ["config", "user.name", "Omni Test"], ["config", "user.email", "omni@example.invalid"],
                         ["add", "."], ["commit", "-q", "--no-gpg-sign", "-m", "base"]] {
                let git = Process()
                git.executableURL = URL(filePath: "/usr/bin/git")
                git.arguments = ["-C", project.path] + args
                git.environment = ["HOME": tmp.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
                git.standardOutput = FileHandle.nullDevice
                git.standardError = FileHandle.nullDevice
                try git.run()
                while git.isRunning { usleep(10_000) }
            }
        }

        func start() async throws -> RustCoreClient {
            let p = Process()
            p.executableURL = root.appendingPathComponent("target/debug/omni-core")
            p.arguments = ["serve"]
            p.environment = ["OMNI_LEGACY_WORKERS": "1", "HOME": tmp.path, "OMNI_NATIVE_HOME": home.path,
                             "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
            try p.run()
            service = p
            for _ in 0..<150 {
                if let client = try? await RustCoreClient.connect(home: home) { return client }
                try await Task.sleep(for: .milliseconds(40))
            }
            return try await RustCoreClient.connect(home: home)
        }

        /// Polls instead of waitUntilExit, which can block a concurrency thread forever.
        func stop() async {
            guard let service else { return }
            if service.isRunning { service.terminate() }
            for _ in 0..<250 where service.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
            self.service = nil
        }

        deinit {
            if service?.isRunning == true { service?.terminate() }
            try? FileManager.default.removeItem(at: tmp)
        }

        func team(leadOnClaude: Bool = false) -> [CoreIPC.Agent] {
            var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: leadOnClaude ? .claude : .codex)
            if leadOnClaude { lead.fallbackClis = [.init(provider: .codex)] }
            var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
            backend.scope = "a.js"
            var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .claude, permission: .edit)
            frontend.scope = "b.js"
            frontend.fallbackWorkers = ["Backend"]
            return [lead, backend, frontend, CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
        }
    }

    func session(_ client: RustCoreClient, _ f: Fixture, team: [CoreIPC.Agent]) async throws -> (RustSession, Latest, Task<Void, Never>) {
        try await client.saveTeam("Team", team: team)
        let s = try RustSession(client: client, project: f.project, preset: "Team", team: try await client.team("Team"),
                                mode: .coordinate(test: "test.js"))
        let latest = Latest()
        let reader = Task {
            for await event in s.events { if case .desktop(let state, _) = event.payload { await latest.set(state) } }
        }
        return (s, latest, reader)
    }

    func until(_ s: RustSession, _ latest: Latest, seconds: Int = 20, _ ok: (DesktopState) -> Bool) async throws -> DesktopState {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try? await s.refresh()
            if let state = await latest.state, ok(state) { return state }
            try await Task.sleep(for: .milliseconds(40))
        }
        let last = await latest.state
        Issue.record("Timed out: status \(last?.status ?? "none"), gate \(last?.gate?.kind ?? "none")")
        throw IPCError.invalidResponse
    }

    @Test func acceptedSteeringChangesOnlyThatInstruction() async throws {
        let f = try Fixture()
        let client = try await f.start()
        #expect(client.health.supports("v1.steer") && client.health.supports("v1.decide_steering") && client.health.supports("v1.reply_preview"))
        let (s, latest, reader) = try await session(client, f, team: f.team())
        defer { reader.cancel() }
        let runID = try await s.createRun(goal: "p10-steer", presetID: "Team", mode: .real)
        let id = try #require(Int64(runID))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" }
        // Nothing can be steered before dispatch.
        await #expect(throws: (any Error).self) { try await s.steer(runID: runID, taskID: "b", text: "Too early") }
        try await s.submitPlan(runID: runID, version: 1)
        let live = try await until(s, latest) { !$0.turns.isEmpty && $0.steeringTasks.contains("b") }
        #expect(!live.steeringTasks.contains("a") && !live.steeringBusy)
        // A started task is refused here and by Core; chat cannot steer.
        await #expect(throws: CoreError.self) { try await s.steer(runID: runID, taskID: "a", text: "Change") }
        await #expect(throws: (any Error).self) { try await client.steer(id, key: "direct-a", taskID: "a", text: "Change") }
        let receipt = try await s.steer(runID: runID, taskID: "b", text: "Include keyboard navigation checks")
        #expect(!receipt.replayed && receipt.requestId == "s1")
        // One pending request at a time; another key for the same run is refused by Core.
        await #expect(throws: (any Error).self) { try await client.steer(id, key: "other", taskID: "b", text: "Another") }
        let gated = try await until(s, latest) { $0.gate?.isSteering == true }
        let gate = try #require(gated.gate)
        #expect(gate.requestId == "s1" && gate.version == 1 && gate.taskId == "b")
        #expect(gate.before == "second" && gate.after == "second with keyboard navigation")
        #expect(gate.proposalDigest?.isEmpty == false && gate.baseDigest?.isEmpty == false)
        #expect(gated.steerOutcome?.step == "proposed" && gated.steerOutcome?.taskID == "b")
        // A stale version is refused before sending.
        await #expect(throws: CoreError.self) { try await s.decideSteering(runID: runID, requestID: "s1", version: 2, accept: true) }
        try await s.decideSteering(runID: runID, requestID: "s1", version: 1, accept: true)
        // The same decision replays; a different one cannot reopen the closed gate.
        let key = RustCoreClient.steeringDecisionKey(run: id, requestID: "s1", version: 1, accept: true)
        #expect(try await client.decideSteering(id, key: key, requestID: "s1", version: 1, accept: true).replayed)
        await #expect(throws: (any Error).self) {
            try await client.decideSteering(id, key: RustCoreClient.steeringDecisionKey(run: id, requestID: "s1", version: 1, accept: false),
                                            requestID: "s1", version: 1, accept: false)
        }
        // Deciding again from the app is refused locally: the gate is gone, nothing is resent.
        await #expect(throws: CoreError.self) { try await s.decideSteering(runID: runID, requestID: "s1", version: 1, accept: true) }
        let done = try await until(s, latest, seconds: 30) { $0.status == "awaiting_human" }
        #expect(done.steerOutcome?.step == "applied" && done.steerOutcome?.taskID == "b")
        #expect(try await client.graph(id).tasks.first { $0.id == "b" }?.task.contains("keyboard") == true)
        let timeline = try await client.timeline(id, after: 0, through: try await client.snapshot(id).throughSeq)
        let words = timeline.items.map(\.text).joined()
        #expect(!words.contains("Include keyboard") && words.contains("Áp dụng chỉ dẫn mới cho b"))
        // A reconnecting session reads the durable outcome and sends nothing.
        let again = try RustSession(client: try await RustCoreClient.connect(home: f.home), project: f.project, preset: "Team",
                                    team: f.team(), mode: .coordinate(test: "test.js"), runID: id)
        let latestAgain = Latest()
        let readerAgain = Task { for await e in again.events { if case .desktop(let st, _) = e.payload { await latestAgain.set(st) } } }
        defer { readerAgain.cancel() }
        let reopened = try await until(again, latestAgain) { $0.steerOutcome != nil }
        #expect(reopened.steerOutcome?.step == "applied" && reopened.gate == nil && reopened.steeringDecisionProblem == nil)
        await f.stop()
    }

    @Test func rejectionKeepsInstructionAndAnInterruptedSteeredRunNeedsRetry() async throws {
        let f = try Fixture()
        var client = try await f.start()
        let (s, latest, reader) = try await session(client, f, team: f.team())
        defer { reader.cancel() }
        let runID = try await s.createRun(goal: "p10-steer", presetID: "Team", mode: .real)
        let id = try #require(Int64(runID))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" }
        try await s.submitPlan(runID: runID, version: 1)
        _ = try await until(s, latest) { $0.steeringTasks.contains("b") }
        try await s.steer(runID: runID, taskID: "b", text: "Include keyboard navigation checks")
        _ = try await until(s, latest) { $0.gate?.isSteering == true }
        try await s.decideSteering(runID: runID, requestID: "s1", version: 1, accept: false)
        let after = try await until(s, latest, seconds: 30) { $0.status == "awaiting_human" }
        #expect(after.steerOutcome?.step == "decided" && after.steerOutcome?.decision == "reject")
        #expect(try await client.graph(id).tasks.first { $0.id == "b" }?.task == "second")

        // Second run: Core stops at the steering gate. Recovery refuses reuse; nothing restarts by itself.
        let second = try await s.createRun(goal: "p10-steer", presetID: "Team", mode: .real)
        let sid = try #require(Int64(second))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" }
        try await s.submitPlan(runID: second, version: 1)
        _ = try await until(s, latest) { $0.steeringTasks.contains("b") }
        try await s.steer(runID: second, taskID: "b", text: "Include keyboard navigation checks")
        _ = try await until(s, latest) { $0.gate?.isSteering == true }
        await f.stop()
        client = try await f.start()
        let stopped = try await until(s, latest) { $0.status == "interrupted" && $0.sessionRecovery != nil }
        #expect(stopped.sessionRecovery?.state == "retry_required" && stopped.gate == nil)
        await #expect(throws: (any Error).self) { try await s.decideSteering(runID: second, requestID: "s1", version: 1, accept: true) }
        await #expect(throws: CoreError.self) { try await s.recoverSession(runID: second) }
        #expect(try await client.history().filter { $0.id > sid }.isEmpty)
        await f.stop()
    }

    @Test func previewsAreTransientAndTheSavedAnswerWins() async throws {
        let f = try Fixture()
        let client = try await f.start()
        let (s, latest, reader) = try await session(client, f, team: f.team(leadOnClaude: true))
        defer { reader.cancel() }
        let runID = try await s.createRun(goal: "p10-stream", presetID: "Team", mode: .real)
        let id = try #require(Int64(runID))
        _ = try await until(s, latest) { $0.gate?.kind == "plan" && $0.conversation?.canSend == true }
        let first = try await s.sendChat(runID: runID, text: "Explain the plan")
        let live = try await until(s, latest) { $0.previews?.text(for: first.messageId) != nil }
        let row = try #require(live.conversation?.items.first { $0.messageId == first.messageId })
        #expect(row.answer == nil && live.previews?.text(for: first.messageId)?.hasPrefix("Hello world.") == true)
        #expect(live.previews?.text(for: first.messageId)?.contains("PRIVATE") == false)
        // The saved answer replaces the preview and polling stops for that row.
        let saved = try await until(s, latest) { $0.conversation?.items.first { $0.messageId == first.messageId }?.answer != nil }
        #expect(saved.previews?.text(for: first.messageId) == nil)
        // A provider change starts a new generation; the final text is the fallback's own answer.
        let second = try await s.sendChat(runID: runID, text: "fallback-now")
        let answered = try await until(s, latest) { $0.conversation?.items.first { $0.messageId == second.messageId }?.answer != nil }
        #expect(answered.conversation?.items.first { $0.messageId == second.messageId }?.answer == "Fallback answer")
        let preview = try await client.replyPreview(id, messageID: second.messageId)
        #expect(preview.generation == 2 && preview.state == "final" && preview.text == "Fallback answer")
        await #expect(throws: (any Error).self) { try await client.replyPreview(id, messageID: 99) }
        // Cancellation ends polling and drops any transient text.
        try await s.controlRun(runID: runID, action: .cancel)
        let cancelled = try await until(s, latest) { $0.status == "cancelled" }
        #expect(cancelled.previews == nil)
        await f.stop()
    }
}
