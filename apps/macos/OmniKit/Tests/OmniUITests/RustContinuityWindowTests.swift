import Darwin
import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// Lead P4 window tests against real disposable Rust Core and P15 CLI doubles.
/// Exercises underscore task ID (`api_route`), two pending workers, peer veto, stale & crossed
/// answers after reassignment (`dialogue-transfer`), pause, cancellation, replay after restart,
/// changed payload rejection under same key, unchanged completed sibling, and zero private logs.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustContinuityWindowTests {
    @Test func reassignmentTransferStaleAnswerPauseReplayAndUnchangedSibling() async throws {
        let f = try await WindowContinuityFixture.create()
        var direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)

        let window1 = try await RustWindow.open(f.project, home: f.state)
        let window2 = try await RustWindow.open(f.project, home: f.state)
        let d1 = try #require(window1.workspace.discovery)

        // Start a linked run with goal `dialogue-transfer` and `worker_questions: true`.
        let opened = try #require(await d1.openThread(provider: .codex))
        let thread = opened.thread
        #expect(await d1.sendText("private discovery phrase"))
        _ = try await d1.waitUntilSettled()
        #expect(await d1.editDesign(CoreIPC.DesignProposal(
            goal: "dialogue-transfer", approach: "Two modules", acceptance: "Sum is three"
        )))
        let dDigest = try #require(d1.snapshot?.design?.digest)
        #expect(await d1.decideDesign(digest: dDigest, decision: .approve))
        #expect(await d1.proposeTeam(
            preset: "Pool", test: "test.js",
            workers: ["Backend", "Frontend"], workerQuestions: true, key: "transfer-team"
        ))
        let aDigest = try #require(d1.snapshot?.assembly?.digest)
        let runID = try #require(await window1.workspace.startDiscoveryPlan(assemblyDigest: aDigest, key: "transfer-start"))

        let planGate = try await f.waitGate(direct, runID: runID, kind: "plan")
        await window1.workspace.open(run: runID)
        await window1.model.approvePlan(version: planGate.version)

        // Wait for `api_route` (underscore in task ID!) to ask from executor `Frontend`.
        let firstSnap = try await f.waitWorkerQuestion(direct, runID: runID, executor: "Frontend")
        let old = try #require(firstSnap.workerQuestions?.first)
        #expect(old.taskId == "api_route" && old.executor == "Frontend")

        let beforeDialogue = try await direct.workerDialogue(runID: runID, taskID: "api_route", through: firstSnap.throughSeq)
        #expect(beforeDialogue.items.count == 2)

        // Stop Frontend's turn for `api_route`, wait for recovery gate, verify old question expires.
        let oldTurn = try #require(firstSnap.turns?.first { $0.taskId == "api_route" && $0.turnId == old.turnId })
        try await direct.control(runID, turn: oldTurn, action: .stop)
        let recoveryGate = try await f.waitGate(direct, runID: runID, kind: "recovery")
        let oldAnswer = [CoreIPC.QuestionAnswer(id: "method", selected: ["one"])]
        await #expect(throws: Error.self) {
            _ = try await direct.workerAnswer(
                runID: runID, taskID: old.taskId, turnID: old.turnId, requestID: old.requestId,
                key: "answer-old", answers: oldAnswer
            )
        }

        // Reassign `api_route` to Backend using the recovery gate version.
        try await direct.recover(runID, gate: recoveryGate, worker: "Backend")

        // Both windows refresh and see the replacement Backend question with NEW turn_id & request_id.
        let nextSnap = try await f.waitWorkerQuestion(direct, runID: runID, executor: "Backend")
        let active = try #require(nextSnap.workerQuestions?.first)
        #expect(active.taskId == "api_route" && active.executor == "Backend")
        #expect(active.turnId != old.turnId && active.requestId != old.requestId)
        await window1.workspace.open(run: runID)
        await window2.workspace.open(run: runID)
        #expect(window1.model.desktop?.workerQuestions.first == active)
        #expect(window2.model.desktop?.workerQuestions.first == active)
        #expect(window1.model.desktop?.canAnswerWorkerQuestion(active) == true)
        #expect(window1.model.desktop?.canAnswerWorkerQuestion(old) == false)

        // Stale old IDs and mixed (new turn + old request_id) are both rejected.
        await #expect(throws: Error.self) {
            _ = try await direct.workerAnswer(
                runID: runID, taskID: old.taskId, turnID: old.turnId, requestID: old.requestId,
                key: "stale-after-reassign", answers: oldAnswer
            )
        }
        await #expect(throws: Error.self) {
            _ = try await direct.workerAnswer(
                runID: runID, taskID: active.taskId, turnID: active.turnId, requestID: old.requestId,
                key: "crossed-ids", answers: oldAnswer
            )
        }

        // Pause the run: answering is blocked while paused, then resumes cleanly.
        await window1.model.controlRun(.pause)
        _ = try await f.waitStatus(direct, runID: runID, status: "paused")
        await window1.workspace.open(run: runID)
        #expect(window1.model.desktop?.canAnswerWorkerQuestion(active) == false)
        await #expect(throws: Error.self) {
            _ = try await direct.workerAnswer(
                runID: runID, taskID: active.taskId, turnID: active.turnId, requestID: active.requestId,
                key: "while-paused", answers: oldAnswer
            )
        }
        await window1.model.controlRun(.resume)
        _ = try await f.waitStatus(direct, runID: runID, status: "running")
        await window1.workspace.open(run: runID)
        #expect(window1.model.desktop?.canAnswerWorkerQuestion(active) == true)

        // Submit the human answer via window1 AppModel with a fresh key for the replacement attempt.
        #expect(await window1.model.answerWorkerQuestion(active, answers: oldAnswer, explicitKey: "answer-route"))

        // Run reaches `awaiting_human`: completed sibling `a` has 1 attempt; `api_route` has 1 card & 2 attempts.
        _ = try await f.waitStatus(direct, runID: runID, status: "awaiting_human")
        let cards = try await direct.agents(runID)
        let cardA = cards.cards.filter { $0.taskId == "a" }
        let cardRoute = cards.cards.filter { $0.taskId == "api_route" }
        #expect(cardA.count == 1 && cardA[0].attempts.count == 1)
        #expect(cardRoute.count == 1 && cardRoute[0].attempts.count == 2)
        #expect(cardRoute[0].attempts[0].executor == "Frontend")
        #expect(cardRoute[0].attempts[1].executor == "Backend")

        // Thread timeline has task/turn references and zero private question text.
        let feed = try await direct.threadTimeline(thread: thread, limit: 100)
        let feedJSON = String(data: try JSONEncoder().encode(feed), encoding: .utf8) ?? ""
        #expect(!feedJSON.contains("private-method"))
        let stopItem = try #require(feed.items.first { $0.kind == "stop_turn" })
        let recItem = try #require(feed.items.first { $0.kind == "recovery_selected" })
        let ansItem = try #require(feed.items.first { $0.kind == "worker_answer" })
        #expect(stopItem.taskId == "api_route" && stopItem.turnId == old.turnId)
        #expect(recItem.taskId == "api_route")
        #expect(ansItem.taskId == "api_route" && ansItem.turnId == active.turnId)

        // Activity logs in both windows MUST contain zero raw dialogue or answers.
        await window1.workspace.open(run: runID)
        await window2.workspace.open(run: runID)
        for log in [window1.model.store.log, window2.model.store.log] {
            #expect(!log.contains { $0.text.contains("private-method") || ($0.raw?.contains("private-method") ?? false) })
        }

        // Restart Core: bounded `worker_dialogue` unchanged, exact replay returns `replayed: true`,
        // changed payload under same key is REJECTED, and project files remain untouched.
        await f.interrupt()
        direct = try await f.launch()
        let afterRestartDialogue = try await direct.workerDialogue(runID: runID, taskID: "api_route", through: firstSnap.throughSeq)
        #expect(afterRestartDialogue == beforeDialogue)

        let replayed = try await direct.workerAnswer(
            runID: runID, taskID: active.taskId, turnID: active.turnId, requestID: active.requestId,
            key: "answer-route", answers: oldAnswer
        )
        #expect(replayed.accepted && replayed.replayed)

        // Changed payload under the same key MUST fail!
        let changedAnswer = [CoreIPC.QuestionAnswer(id: "method", selected: ["two"])]
        await #expect(throws: Error.self) {
            _ = try await direct.workerAnswer(
                runID: runID, taskID: active.taskId, turnID: active.turnId, requestID: active.requestId,
                key: "answer-route", answers: changedAnswer
            )
        }
        let events = try await direct.events(after: CoreIPC.Cursor(runID: runID), through: try await direct.snapshot(runID))
        #expect(events.filter { $0.kind == "worker_answer" }.count == 1)
        #expect(try String(contentsOf: f.project.appendingPathComponent("a.js"), encoding: .utf8) == "// BASE_A")
        #expect(try String(contentsOf: f.project.appendingPathComponent("b.js"), encoding: .utf8) == "// BASE_B")
        await f.stop()
    }

    @Test func twoPendingWorkersPeerVetoAndCancellationKeepLogsPrivate() async throws {
        let f = try await WindowContinuityFixture.create()
        let direct = try await f.launch()
        let window = try await RustWindow.open(f.project, home: f.state)

        // 1. Two pending workers simultaneously (`dialogue-both`), then cancel: live questions retire.
        let bothJob = try CoreIPC.Job(
            key: "win-both", project: f.project, goal: "dialogue-both",
            team: f.team, mode: .coordinate(test: "test.js"),
            interactive: true, workerQuestions: true
        )
        let bothRun = try await direct.start(bothJob)
        let bothGate = try await f.waitGate(direct, runID: bothRun.id, kind: "plan")
        _ = try await direct.approvePlan(bothRun.id, version: bothGate.version)

        let deadline = ContinuousClock.now + .seconds(15)
        var snap = try await direct.snapshot(bothRun.id)
        while (snap.workerQuestions?.count ?? 0) < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            snap = try await direct.snapshot(bothRun.id)
        }
        let pair = try #require(snap.workerQuestions)
        #expect(pair.count == 2)
        await window.workspace.open(run: bothRun.id)
        #expect(window.model.desktop?.workerQuestions.count == 2)

        // Cancel the run: live questions clear and late answer fails.
        await window.model.controlRun(.cancel)
        _ = try await f.waitStatus(direct, runID: bothRun.id, status: "cancelled")
        let afterCancel = try await direct.snapshot(bothRun.id)
        #expect((afterCancel.workerQuestions ?? []).isEmpty)
        await #expect(throws: Error.self) {
            _ = try await direct.workerAnswer(
                runID: bothRun.id, taskID: pair[0].taskId, turnID: pair[0].turnId,
                requestID: pair[0].requestId, key: "late-cancel",
                answers: [CoreIPC.QuestionAnswer(id: pair[0].questions[0].id, text: "x")]
            )
        }

        // 2. Peer veto (`dialogue-veto Use one unit`): escalates to human, dialogue shows veto, zero private logs.
        let vetoJob = try CoreIPC.Job(
            key: "win-veto", project: f.project, goal: "dialogue-veto Use one unit",
            team: f.team, mode: .coordinate(test: "test.js"),
            interactive: true, workerQuestions: true
        )
        let vetoRun = try await direct.start(vetoJob)
        let vetoGate = try await f.waitGate(direct, runID: vetoRun.id, kind: "plan")
        _ = try await direct.approvePlan(vetoRun.id, version: vetoGate.version)

        let vetoSnap = try await f.waitAnyWorkerQuestion(direct, runID: vetoRun.id)
        let escalated = try #require(vetoSnap.workerQuestions?.first)
        await window.workspace.open(run: vetoRun.id)
        #expect(window.model.desktop?.workerDialogue.contains { $0.kind == "worker_peer_checked" && $0.confirmed == false } == true)
        #expect(window.model.desktop?.workerDialogue.contains { $0.kind == "worker_escalated" } == true)
        #expect(await window.model.answerWorkerQuestion(
            escalated,
            answers: [CoreIPC.QuestionAnswer(id: escalated.questions[0].id, text: "Use one unit")],
            explicitKey: "win-veto-ans"
        ))
        _ = try await f.waitStatus(direct, runID: vetoRun.id, status: "awaiting_human")
        await window.workspace.open(run: vetoRun.id)
        #expect(!window.model.store.log.contains {
            $0.text.contains("Use one unit") || $0.text.contains("private-method")
                || ($0.raw?.contains("Use one unit") ?? false)
        })
        await f.stop()
    }
}

/// Disposable P15 fixture with local Git repo for P4 continuity window tests.
private final class WindowContinuityFixture: @unchecked Sendable {
    let root: URL, home: URL, state: URL, project: URL
    let team: [CoreIPC.Agent]
    private var service: Process?

    static func create() async throws -> WindowContinuityFixture {
        let fixture = try WindowContinuityFixture()
        try await fixture.initGitRepo()
        return fixture
    }

    private init() throws {
        root = URL(filePath: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]!)
        home = URL(filePath: "/private/tmp").appendingPathComponent("p4-win-" + UUID().uuidString)
        state = home.appendingPathComponent("state")
        project = home.appendingPathComponent("project")
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for sub in [".codex", ".claude", ".gemini", ".local/bin", "project", "state", "tmp"] {
            try fm.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let files = [
            "a.js": "// BASE_A",
            "b.js": "// BASE_B",
            "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));",
        ]
        for (name, content) in files {
            try Data(content.utf8).write(to: project.appendingPathComponent(name))
        }

        let bin = home.appendingPathComponent(".local/bin")
        let cc = Process()
        cc.executableURL = URL(filePath: "/usr/bin/cc")
        cc.arguments = ["-DP15", "-I", root.appendingPathComponent("tests/fixtures").path,
                        root.appendingPathComponent("tests/fixtures/recovery.c").path,
                        "-o", bin.appendingPathComponent("codex").path]
        cc.standardOutput = FileHandle.nullDevice
        try cc.run()
        while cc.isRunning { usleep(10_000) }
        guard cc.terminationStatus == 0 else { throw IPCError.invalidRequest }
        for name in ["claude", "agy"] {
            try fm.copyItem(at: bin.appendingPathComponent("codex"), to: bin.appendingPathComponent(name))
        }
        for name in ["codex", "claude", "agy"] {
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin.appendingPathComponent(name).path)
        }

        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.fallbackWorkers = ["Backend"]
        team = [
            CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex),
            backend,
            frontend,
            CoreIPC.Agent(name: "Review", role: .reviewer, provider: .codex),
        ]
    }

    deinit {
        if service?.isRunning == true { kill(service!.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: home)
    }

    private func initGitRepo() async throws {
        @discardableResult func git(_ args: String...) async throws -> Int32 {
            let run = Process()
            run.executableURL = URL(filePath: "/usr/bin/git")
            run.arguments = ["-C", project.path] + args
            run.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
            run.standardOutput = FileHandle.nullDevice
            run.standardError = FileHandle.nullDevice
            try run.run()
            while run.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            return run.terminationStatus
        }
        guard try await git("init", "-q") == 0 else { throw IPCError.invalidRequest }
        _ = try await git("config", "user.name", "Omni Test")
        _ = try await git("config", "user.email", "omni@example.invalid")
        _ = try await git("add", ".")
        guard try await git("commit", "-q", "--no-gpg-sign", "-m", "base") == 0 else { throw IPCError.invalidRequest }
    }

    func launch() async throws -> RustCoreClient {
        let p = Process()
        p.executableURL = root.appendingPathComponent("target/debug/omni-core")
        p.arguments = ["serve"]
        p.currentDirectoryURL = home
        p.environment = ["OMNI_LEGACY_WORKERS": "1", "HOME": home.path, "OMNI_NATIVE_HOME": state.path,
                         "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        try p.run()
        service = p
        for _ in 0..<150 {
            if let client = try? await RustCoreClient.connect(home: state),
               client.health.pid == Int(p.processIdentifier) {
                return client
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        return try await RustCoreClient.connect(home: state)
    }

    func interrupt() async {
        guard let p = service else { return }
        service = nil
        kill(p.processIdentifier, SIGKILL)
        for _ in 0..<100 where p.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func stop() async {
        guard let p = service else { return }
        service = nil
        kill(p.processIdentifier, SIGTERM)
        for _ in 0..<100 where p.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    func waitGate(_ client: RustCoreClient, runID: Int64, kind: String,
                  timeout: Duration = .seconds(20)) async throws -> CoreIPC.Gate {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.snapshot(runID)
            if let gate = snap.gate, gate.kind == kind { return gate }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try await client.snapshot(runID)
        guard let gate = final.gate, gate.kind == kind else { throw IPCError.invalidResponse }
        return gate
    }

    func waitStatus(_ client: RustCoreClient, runID: Int64, status: String,
                    timeout: Duration = .seconds(25)) async throws -> CoreIPC.Snapshot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.snapshot(runID)
            if snap.run.status == status { return snap }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try await client.snapshot(runID)
        guard final.run.status == status else { throw IPCError.invalidResponse }
        return final
    }

    func waitWorkerQuestion(_ client: RustCoreClient, runID: Int64, executor: String,
                            timeout: Duration = .seconds(20)) async throws -> CoreIPC.Snapshot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.snapshot(runID)
            if snap.workerQuestions?.contains(where: { $0.executor == executor }) == true { return snap }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try await client.snapshot(runID)
        guard final.workerQuestions?.contains(where: { $0.executor == executor }) == true else {
            throw IPCError.invalidResponse
        }
        return final
    }

    func waitAnyWorkerQuestion(_ client: RustCoreClient, runID: Int64,
                               timeout: Duration = .seconds(20)) async throws -> CoreIPC.Snapshot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.snapshot(runID)
            if !(snap.workerQuestions ?? []).isEmpty { return snap }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try await client.snapshot(runID)
        guard !(final.workerQuestions ?? []).isEmpty else { throw IPCError.invalidResponse }
        return final
    }
}
