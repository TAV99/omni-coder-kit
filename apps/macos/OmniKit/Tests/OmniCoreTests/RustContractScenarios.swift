import CryptoKit
import Foundation
import Testing
@testable import OmniCore

/// P15B: the P15A scenarios through RustCoreClient against the same private fixture socket.
/// Each test is named after its scenario file and compares the same normalized observation
/// with native/tests/scenarios/<id>.json. A missing file is a failure, never a pass.
extension RustContractTests {
    @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    struct Scenarios {
        @Test func conversation() async throws {
            let f = try P15Fixture()
            var client = try await f.launch()
            let job = try f.job("questions", "p08-live", interactiveQuestions: true)
            let id = try await f.start(client, job)
            let gate = try await f.gate(client, id, "clarification")
            #expect(gate.questionId == "q1")
            let answer = [CoreIPC.QuestionAnswer(id: "methods", selected: ["email"])]
            #expect(try await !client.answerQuestions(id, questionId: "q1", version: 1, key: "choice", answers: answer).replayed)
            #expect(try await client.answerQuestions(id, questionId: "q1", version: 1, key: "choice", answers: answer).replayed)
            _ = try await f.gate(client, id, "plan")
            // The receipt is dropped: the app keeps only the key, reconnects and replays the same send.
            _ = try await client.chat(id, key: "lost", text: "remember-lotus")
            client = try await RustCoreClient.connect(home: f.state)
            let thread = try await f.wait { () -> CoreIPC.Conversation? in
                let page = try await client.conversation(id)
                #expect(page.items.first?.state != "failed")
                return page.items.first?.answer == "blue-42" ? page : nil
            }
            #expect(try await client.chat(id, key: "lost", text: "remember-lotus").replayed)
            #expect(thread.items.count == 1)
            #expect(try await f.gate(client, id, "plan").version == 1)
            let events = try await f.events(client, id)
            #expect(P15Fixture.ordered(events, ["question_answered", "lead_message", "lead_answer"]))
            try await f.cancel(client, id)
            try f.trace("conversation", [
                "case": "conversation", "question_version": gate.version,
                "messages": P15Fixture.count(events, "lead_message"), "answers": P15Fixture.count(events, "lead_answer"),
                "forms": P15Fixture.count(events, "question_answered"), "worker_calls": P15Fixture.count(events, "task_started")])
            await f.stop()
        }

        @Test func parallel() async throws {
            let f = try P15Fixture()
            let other = try f.secondProject()
            let client = try await f.launch()
            let a = try await f.start(client, try f.job("one", "sum"))
            let b = try await f.start(client, try f.job("two", "sum", project: other))
            #expect(a != b)
            _ = try await f.gate(client, b, "plan")
            try await f.approve(client, a)
            try await f.approve(client, b)
            for id in [a, b] {
                _ = try await f.status(client, id, "awaiting_human")
                let deck = try await client.allAgents(id)
                let card = { (name: String) in deck.cards.first { $0.cardId == name } }
                let second = try #require(card("worker:b"))
                #expect(P15Fixture.count(try await f.events(client, id), "task_started") == 3)
                try f.trace("parallel", [
                    "case": "parallel", "a_calls": card("worker:a")?.attempts.count ?? -1, "b_calls": second.attempts.count,
                    "owner": second.owner, "executor": second.executor, "reason": second.attempts.first?.reason ?? "",
                    "revision": try await client.graph(id).revision ?? -1])
            }
            // Actual provider launches, counted independently of Core's journal.
            #expect(f.launches(".claude") == 4 && f.launches(".gemini") == 2)
            await f.stop()
        }

        @Test func streaming() async throws {
            let f = try P15Fixture()
            let client = try await f.launch()
            var team = f.team
            team[0].provider = .claude
            team[0].fallbackClis = [.init(provider: .codex)]
            let id = try await f.start(client, try f.job("stream", "p10-stream", team: team))
            _ = try await f.gate(client, id, "plan")
            _ = try await client.chat(id, key: "stream", text: "fallback-now")
            _ = try await f.wait { () -> CoreIPC.ReplyPreview? in
                let p = try await client.replyPreview(id, messageID: 1)
                return p.state == "live" && !p.text.isEmpty ? p : nil
            }
            #expect(try await client.conversation(id).items.first?.answer == nil)
            // The live preview is discarded on reconnect; the saved answer comes from generation two.
            let again = try await RustCoreClient.connect(home: f.state)
            _ = try await f.wait { () -> CoreIPC.Conversation? in
                let page = try await again.conversation(id)
                return page.items.first?.answer == "Fallback answer" ? page : nil
            }
            let preview = try await again.replyPreview(id, messageID: 1)
            #expect(preview.text == "Fallback answer")
            let events = try await f.events(again, id)
            try await f.cancel(again, id)
            var steerTeam = f.team
            steerTeam[2].provider = .claude
            let steered = try await f.start(again, try f.job("steer", "p10-steer", team: steerTeam))
            try await f.approve(again, steered)
            _ = try await f.wait { () -> Bool? in try await again.snapshot(steered).turns?.isEmpty == false ? true : nil }
            _ = try await again.steer(steered, key: "change", taskID: "b", text: "Include keyboard navigation")
            #expect(try await f.gate(again, steered, "steering").after == "second with keyboard navigation")
            #expect(try await !again.decideSteering(steered, key: "reject", requestID: "s1", version: 1, accept: false).replayed)
            #expect(try await again.decideSteering(steered, key: "reject", requestID: "s1", version: 1, accept: false).replayed)
            _ = try await f.status(again, steered, "awaiting_human")
            #expect(try await again.graph(steered).tasks[1].task == "second")
            try f.trace("streaming", [
                "case": "streaming", "generation": preview.generation, "state": preview.state,
                "answers": P15Fixture.count(events, "lead_answer"),
                "steer_applied": P15Fixture.count(try await f.events(again, steered), "steer_applied")])
            await f.stop()
        }

        @Test func quota() async throws {
            let f = try P15Fixture()
            let client = try await f.launch()
            var claims: [Int] = []
            for scenario in ["unknown", "known", "cancel"] {
                let reset = Int(Date().timeIntervalSince1970) + (scenario == "cancel" ? 10 : 5)
                let before = f.launches(".gemini")
                var team = f.team
                var goal = "sum"
                if scenario != "unknown" {
                    goal = "p11-worker \(reset)"
                    team[2].fallbackWorkers = []
                }
                let id = try await f.start(client, try f.job(scenario, goal, team: team))
                _ = try await f.gate(client, id, "plan")
                _ = try await client.setQuotaPolicy(id, key: "wait", maxWaitSeconds: 15)
                try await f.approve(client, id)
                if scenario == "cancel" {
                    _ = try await f.wait { () -> Bool? in try await client.quota(id).waits.first?.state == "waiting" ? true : nil }
                    try await f.cancel(client, id)
                } else {
                    _ = try await f.status(client, id, "awaiting_human", seconds: 40)
                }
                let q = try await client.quota(id)
                if scenario == "unknown" { #expect(q.waits.isEmpty) }
                if scenario == "known" {
                    #expect(q.waits.first?.state == "resumed")
                    #expect(try await client.graph(id).tasks[1].taskAttempt == 2)
                    #expect(Int(Date().timeIntervalSince1970) >= reset)
                }
                let retries = P15Fixture.count(try await f.events(client, id), "quota_retry_claimed")
                #expect(f.launches(".gemini") - before == 1 + retries)
                claims.append(retries)
            }
            try f.trace("quota", ["case": "quota", "unknown": claims[0], "known": claims[1], "cancelled": claims[2]])
            await f.stop()
        }

        @Test func tools() async throws {
            let f = try P15Fixture()
            let team = try f.docsProject()
            let client = try await f.launch()
            try f.registerTool()
            var launches: [Int] = []
            for (decision, state) in [(CoreIPC.ToolDecision.deny, "denied"), (.allowOnce, "succeeded")] {
                let id = try await f.start(client, try f.job(decision.rawValue, "p12-lookup", team: team, localTools: true))
                #expect(try await f.gate(client, id, "tool").version == 1)
                #expect(try await !client.decideTool(id, requestId: "t1", version: 1, key: "decision", decision: decision).replayed)
                #expect(try await client.decideTool(id, requestId: "t1", version: 1, key: "decision", decision: decision).replayed)
                _ = try await f.gate(client, id, "plan")
                #expect(try await client.tools(id).requests.first?.state == state)
                launches.append(P15Fixture.count(try await f.events(client, id), "tool_started"))
                try await f.cancel(client, id)
            }
            try f.trace("tools", ["case": "tools", "denied_launches": launches[0], "allowed_launches": launches[1]])
            await f.stop()
        }

        @Test func graph() async throws {
            let f = try P15Fixture()
            let team = try f.structuralProject()
            var client = try await f.launch()
            let id = try await f.start(client, try f.job("graph", "p13-restart", team: team, structural: true))
            try await f.approve(client, id)
            _ = try await f.wait { () -> Bool? in try await client.snapshot(id).canProposeReplan == true ? true : nil }
            _ = try await client.proposeReplan(id, key: "proposal", text: "split")
            #expect(try await f.gate(client, id, "replan").requestId == "r1")
            let proposal = try await client.replan(id, requestId: "r1")
            #expect(try await client.decideReplan(id, requestId: "r1", version: 1, key: "choice", decision: .accept).graphVersion == 2)
            await f.interrupt()
            client = try await f.launch()
            #expect(try await client.decideReplan(id, requestId: "r1", version: 1, key: "choice", decision: .accept).replayed)
            await #expect(throws: (any Error).self) { try await client.changes(id) }
            let graph = try await client.graph(id)
            let recovery = try await client.recoveryStatus(id)
            #expect(recovery.checkpointTasks == proposal.retained ?? [])
            try f.trace("graph", [
                "case": "graph", "retained": recovery.checkpointTasks, "invalidated": proposal.invalidated ?? [],
                "split": proposal.replaced?["b"] ?? [], "version": graph.graphVersion ?? -1,
                "reviews": P15Fixture.count(try await f.events(client, id), "review_approved")])
            await f.stop()
        }

        @Test func recover() async throws {
            let f = try P15Fixture()
            var client = try await f.launch()
            let digest = try f.tree(f.project)
            let id = try await f.start(client, try f.job("parent", "sum", manualRecovery: true))
            try await f.approve(client, id)
            _ = try await f.gate(client, id, "recovery")
            await f.interrupt()
            client = try await f.launch()
            #expect(try await client.recoveryStatus(id).checkpointTasks == ["a"])
            let child = try await client.recover(id, key: "child")
            let replay = try await client.recover(id, key: "child")
            #expect(replay.id == child.id && !child.replayed)
            #expect(try await client.run(child.id).parent == id)
            _ = try await f.gate(client, child.id, "plan")
            #expect(P15Fixture.count(try await f.events(client, child.id), "task_started") == 0)
            try await f.approve(client, child.id)
            let gate = try await f.gate(client, child.id, "recovery")
            try await client.recover(child.id, gate: gate, worker: "Backend")
            let run = try await f.status(client, child.id, "awaiting_human")
            let reused = try await client.graph(child.id).tasks.filter(\.reused).map(\.id)
            let events = try await f.events(client, child.id)
            #expect(P15Fixture.count(events, "plan_approved") == 1)
            #expect(try await client.history().count == 2)
            #expect(P15Fixture.ordered(events, ["plan_approved", "tests_passed", "review_approved"]))
            try f.trace("recover", [
                "case": "recover", "parent_status": try await client.run(id).status, "child_status": run.status,
                "replayed_receipts": replay.replayed ? 1 : 0, "reused_tasks": reused,
                "fresh_test": P15Fixture.count(events, "tests_passed") == 1,
                "fresh_review": P15Fixture.count(events, "review_approved") == 1,
                "project_writes": try f.tree(f.project) == digest ? 0 : 1])
            await f.stop()
        }

        @Test func memory() async throws {
            let f = try P15Fixture()
            let other = try f.secondProject()
            try f.seed()
            var client = try await f.launch()
            let runs = try await client.history()
            #expect(runs.first?.parent == 40)
            let project = f.project.path
            let note = try await client.saveNote(project: project, key: "add", body: "Prefer the saved checkout label.",
                                                 originRun: nil, id: nil, version: nil)
            let ref = CoreIPC.NoteRef(id: note.id, version: 1, digest: try #require(note.digest))
            let notes = try await client.memory(project: other.path)
            await #expect(throws: (any Error).self) {
                try await client.start(try f.job("foreign", "sum", project: other, notes: [ref]))
            }
            let id = try await f.start(client, try f.job("memory", "sum", notes: [ref]))
            _ = try await f.gate(client, id, "plan")
            #expect(try await client.contextBudget(id).includedNoteIds == [note.id])
            _ = try await client.forgetNote(project: project, id: note.id, version: 1, key: "remove")
            await f.interrupt()
            client = try await f.launch()
            await #expect(throws: (any Error).self) { try await client.recover(id, key: "stale") }
            try f.trace("memory", [
                "case": "memory", "schema": try f.userVersion(), "runs": runs.count, "other_notes": notes.items.count,
                "reason": try await client.recoveryStatus(id).state])
            await f.stop()
        }

        /// Rust prepares the reviewed TypeScript candidate and its local receipt, then runs the service.
        /// This test only reads it, edits the one disposable base file and restores its bytes.
        @Test func delivery() async throws {
            let env = ProcessInfo.processInfo.environment
            let root = URL(filePath: try #require(env["OMNI_CONTRACT_DELIVERY"], "Run native/test-swift-contract.sh"))
            let pid = try #require(env["OMNI_CONTRACT_DELIVERY_PID"].flatMap(Int.init), "Run native/test-swift-contract.sh")
            let client = try await RustCoreClient.connect(home: root.appendingPathComponent("state"))
            try #require(client.health.pid == pid)
            let id: Int64 = 1
            _ = try await client.run(id)
            let snapshot = try await client.snapshot(id)
            let events = try await client.events(after: CoreIPC.Cursor(runID: id), through: snapshot)
            let changes = try await client.changes(id)
            let ready = try await client.ship(id)
            #expect(ready.state == "ready" && ready.digest == changes.digest)
            let status = try await client.githubStatus(id)
            let receipt = try #require(status.pr)
            #expect(receipt.state == "verified" && receipt.digest == changes.digest)
            let draft = try await client.shipDraft(id, digest: changes.digest)
            #expect(try await client.shipDraft(id, digest: changes.digest) == draft)
            #expect(try await client.githubStatus(id) == status)
            #expect(P15Fixture.ordered(events, ["build_passed", "tests_passed", "review_approved",
                                                "candidate_accepted", "github_verified"]))

            // A changed base makes the reviewed candidate stale. Only this disposable file changes.
            let base = root.appendingPathComponent("project/src/index.ts")
            let saved = try Data(contentsOf: base)
            defer { try? saved.write(to: base) }
            try Data("// changed after review".utf8).write(to: base)
            let stale = try await client.ship(id)
            #expect(stale.state == "stale" && !stale.canExport)
            await #expect(throws: IPCError.self) { try await client.shipDraft(id, digest: changes.digest) }
            await #expect(throws: IPCError.self) { try await client.exportPatch(id, digest: changes.digest) }
            await #expect(throws: IPCError.self) { try await client.decide(changes, accept: true) }
            try saved.write(to: base)
            try P15Fixture.compare(root: URL(filePath: try #require(env["OMNI_CONTRACT_NATIVE"])), "delivery", [
                "case": "delivery", "builds": P15Fixture.count(events, "build_passed"), "files": changes.files.count,
                "receipts": P15Fixture.count(events, "github_verified"), "state": stale.state, "published": draft.published])
        }

        @Test func compatibility() async throws {
            let f = try P15Fixture()
            try f.seed()
            let client = try await f.launch()
            let id: Int64 = 41
            let before = try await f.events(client, id)
            // The same socket, but only the three methods an older Core would advertise.
            let legacy = RustCoreClient(health: try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
                #"{"protocol":1,"pid":\#(client.health.pid),"running":0,"version":"\#(client.health.version)","methods":["v1.health","v1.snapshot","v1.events"]}"#.utf8)),
                home: f.state)
            #expect(!legacy.supportsMemory && !legacy.supportsStructuralReplans && !legacy.supportsLocalTools)
            let snapshot = try await legacy.snapshot(id)
            #expect(snapshot.run.status == "cancelled" && snapshot.gate == nil)
            let raw = try await legacy.events(after: CoreIPC.Cursor(runID: id), through: snapshot)
            #expect(raw.map(\.seq) == before.map(\.seq))
            // A mutation the legacy health does not list is never sent.
            await #expect(throws: IPCError.self) {
                try await legacy.saveNote(project: f.project.path, key: "legacy", body: "Legacy client", originRun: nil, id: nil, version: nil)
            }
            #expect(try await client.memory(project: f.project.path).items.isEmpty)
            let timeline = try await client.timeline(id, after: 0, through: snapshot.throughSeq)
            let after = try await f.events(client, id)
            #expect(after.map(\.seq) == before.map(\.seq))
            try f.trace("compatibility", [
                "case": "compatibility", "unknown": P15Fixture.count(before, "future_observation"),
                "mutations": after.count - before.count,
                "visible": timeline.items.filter { $0.kind == "future_observation" }.count])
            await f.stop()
        }
    }
}

/// A private HOME, state, project and daemon per scenario, as the P15A harness builds them.
/// Providers are the compiled P15 doubles, which also log each launch per provider directory.
final class P15Fixture: @unchecked Sendable {
    let root: URL, home: URL, state: URL, project: URL
    var team: [CoreIPC.Agent]
    private var service: Process?

    init() throws {
        root = URL(filePath: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]!)
        home = URL(filePath: "/private/tmp").appendingPathComponent("p15-" + UUID().uuidString)
        state = home.appendingPathComponent("state")
        project = home.appendingPathComponent("project")
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for sub in [".codex", ".claude", ".gemini", ".local/bin", "project", "state", "tmp"] {
            try fm.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let bin = home.appendingPathComponent(".local/bin")
        try Self.run("/usr/bin/cc", ["-DP15", "-I", root.appendingPathComponent("tests/fixtures").path,
                                     root.appendingPathComponent("tests/fixtures/recovery.c").path, "-o", bin.appendingPathComponent("codex").path])
        // One file under three names, so macOS checks it once.
        for name in ["claude", "agy"] { try fm.linkItem(at: bin.appendingPathComponent("codex"), to: bin.appendingPathComponent(name)) }
        for name in ["codex", "claude", "agy"] {
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin.appendingPathComponent(name).path)
        }
        let files = ["a.js": "// BASE_A", "b.js": "// BASE_B",
                     "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));"]
        for (path, content) in files { try Data(content.utf8).write(to: project.appendingPathComponent(path)) }
        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.fallbackWorkers = ["Backend"]
        team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), backend, frontend,
                CoreIPC.Agent(name: "Review", role: .reviewer, provider: .codex)]
    }

    deinit {
        if service?.isRunning == true { kill(service!.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: home)
    }

    static func run(_ tool: String, _ args: [String], input: String? = nil) throws {
        let p = Process()
        p.executableURL = URL(filePath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        if input != nil { p.standardInput = pipe }
        try p.run()
        if let input {
            pipe.fileHandleForWriting.write(Data(input.utf8))
            try pipe.fileHandleForWriting.close()
        }
        while p.isRunning { usleep(10_000) }
        guard p.terminationStatus == 0 else { throw IPCError.invalidRequest }
    }

    /// Mirror the private offline model cache used by the Rust contract doubles.
    func seedCatalog(_ provider: String, models: [String]) throws {
        let dir = state.appendingPathComponent("catalog")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let rows: [[String: Any]] = models.map { ["id": $0, "label": $0, "efforts": [String]()] }
        let data = try JSONSerialization.data(withJSONObject: ["provider": provider, "source": "cli",
            "cli_version": "offline 1.0", "scanned_at": 4_102_444_800, "models": rows])
        let file = dir.appendingPathComponent(provider + ".json")
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// macOS checks a new program the first time it runs. With many fixtures starting at once that took up to
    /// 4 seconds, which is all Core allows for a CLI's version, and a worker then failed before its first call.
    /// Without a home the doubles stop at once and are not counted as launched.
    private func warmCLIs() async throws {
        let started = try ["codex", "claude", "agy"].compactMap { name -> Process? in
            let p = Process()
            p.executableURL = home.appendingPathComponent(".local/bin/" + name)
            guard FileManager.default.isExecutableFile(atPath: p.executableURL!.path) else { return nil }
            p.arguments = ["--version"]
            p.environment = ["HOME": "/nonexistent"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            return p
        }
        for _ in 0..<1500 where started.contains(where: \.isRunning) { try await Task.sleep(for: .milliseconds(20)) }
        for p in started where p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    /// `binary` replaces the Core under test, e.g. an older release for compatibility checks.
    func launch(binary: URL? = nil, legacy: Bool = true) async throws -> RustCoreClient {
        try await warmCLIs()
        let p = Process()
        p.executableURL = binary ?? root.appendingPathComponent("target/debug/omni-core")
        p.arguments = ["serve"]
        p.currentDirectoryURL = home
        // P15 explicitly exercises the archived full-file protocol.
        p.environment = ["HOME": home.path, "OMNI_NATIVE_HOME": state.path,
                         "OMNI_LEGACY_WORKERS": legacy ? "1" : "0",
                         "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        try p.run()
        service = p
        for _ in 0..<150 {
            if let client = try? await RustCoreClient.connect(home: state), client.health.pid == Int(p.processIdentifier) { return client }
            try await Task.sleep(for: .milliseconds(40))
        }
        let client = try await RustCoreClient.connect(home: state)
        #expect(client.health.pid == Int(p.processIdentifier))
        return client
    }

    /// Kills the daemon as a crash would. Polls instead of waitUntilExit.
    func interrupt() async {
        guard let service else { return }
        if service.isRunning { kill(service.processIdentifier, SIGKILL) }
        for _ in 0..<250 where service.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        self.service = nil
        try? await Task.sleep(for: .milliseconds(200))
    }

    func stop() async {
        guard let service else { return }
        if service.isRunning { service.terminate() }
        for _ in 0..<250 where service.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        self.service = nil
    }

    func job(_ key: String, _ goal: String, project: URL? = nil, team: [CoreIPC.Agent]? = nil, manualRecovery: Bool = false,
             interactiveQuestions: Bool = false, localTools: Bool = false, structural: Bool = false,
             notes: [CoreIPC.NoteRef] = []) throws -> CoreIPC.Job {
        try CoreIPC.Job(key: key, project: project ?? self.project, goal: goal, team: team ?? self.team,
                        mode: .coordinate(test: "test.js"), interactive: true, manualRecovery: manualRecovery,
                        interactiveQuestions: interactiveQuestions, localTools: localTools,
                        structuralReplans: structural, leadNotes: notes)
    }

    func start(_ client: RustCoreClient, _ job: CoreIPC.Job) async throws -> Int64 {
        let receipt = try await client.start(job)
        #expect(!receipt.replayed)
        return receipt.id
    }

    func wait<T>(seconds: Int = 30, _ probe: () async throws -> T?) async throws -> T {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if let value = try? await probe() { return value }
            try await Task.sleep(for: .milliseconds(40))
        }
        if let value = try await probe() { return value }
        Issue.record("Timed out")
        throw IPCError.invalidResponse
    }

    func gate(_ client: RustCoreClient, _ id: Int64, _ kind: String) async throws -> CoreIPC.Gate {
        try await wait { () -> CoreIPC.Gate? in
            let gate = try await client.snapshot(id).gate
            return gate?.kind == kind ? gate : nil
        }
    }

    @discardableResult
    func status(_ client: RustCoreClient, _ id: Int64, _ status: String, seconds: Int = 30) async throws -> CoreIPC.Run {
        try await wait(seconds: seconds) { () -> CoreIPC.Run? in
            let run = try await client.snapshot(id).run
            return run.status == status ? run : nil
        }
    }

    func approve(_ client: RustCoreClient, _ id: Int64) async throws {
        let gate = try await gate(client, id, "plan")
        try await client.approvePlan(id, version: gate.version)
    }

    func cancel(_ client: RustCoreClient, _ id: Int64) async throws {
        _ = try await client.control(.cancel, runID: id)
        _ = try await wait { () -> Bool? in
            ["cancelled", "failed", "awaiting_human"].contains(try await client.snapshot(id).run.status) ? true : nil
        }
    }

    /// Polls a snapshot first, then pages events through its inclusive cursor.
    func events(_ client: RustCoreClient, _ id: Int64) async throws -> [CoreIPC.Event] {
        let snapshot = try await client.snapshot(id)
        return try await client.events(after: CoreIPC.Cursor(runID: id), through: snapshot)
    }

    static func count(_ events: [CoreIPC.Event], _ kind: String) -> Int { events.filter { $0.kind == kind }.count }

    static func ordered(_ events: [CoreIPC.Event], _ kinds: [String]) -> Bool {
        var rest = kinds[...]
        for event in events where rest.first == event.kind { rest = rest.dropFirst() }
        return rest.isEmpty
    }

    func launches(_ config: String) -> Int {
        let path = home.appendingPathComponent(config).appendingPathComponent("pids")
        return ((try? String(contentsOf: path, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    func secondProject() throws -> URL {
        let other = home.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        for name in ["a.js", "b.js", "test.js"] {
            try FileManager.default.copyItem(at: project.appendingPathComponent(name), to: other.appendingPathComponent(name))
        }
        return other
    }

    func docsProject() throws -> [CoreIPC.Agent] {
        var team = self.team
        team[0].permission = .read
        team[0].scope = "docs"
        try FileManager.default.createDirectory(at: project.appendingPathComponent("docs"), withIntermediateDirectories: false)
        try Data("Checkout guide".utf8).write(to: project.appendingPathComponent("docs/checkout.md"))
        try Data(#"{"mcpServers":{"project-only":{"command":"NEVER_RUN"}}}"#.utf8).write(to: project.appendingPathComponent(".mcp.json"))
        return team
    }

    func registerTool() throws {
        let exe = home.appendingPathComponent("adapter")
        try Self.run("/usr/bin/cc", [root.appendingPathComponent("tests/fixtures/tool.c").path, "-o", exe.path])
        let pin = SHA256.hash(data: try Data(contentsOf: exe)).map { String(format: "%02x", $0) }.joined()
        let registry: [String: Any] = ["adapters": [[
            "adapter": "docs-local", "operation": "search", "transport": "plugin_json", "executable": exe.path, "sha256": pin,
            "access": "read_only", "arguments": ["query"], "inputs": ["docs/checkout.md"], "result": "text"]]]
        let config = state.appendingPathComponent("tools.json")
        try JSONSerialization.data(withJSONObject: registry).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    }

    func structuralProject() throws -> [CoreIPC.Agent] {
        var team = self.team
        team[1].editFiles = ["c.js"]
        team[2].editFiles = ["d.js"]
        for path in ["c.js", "d.js"] { try Data("// original".utf8).write(to: project.appendingPathComponent(path)) }
        try Data("require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js')+require('./c.js')+require('./d.js'),10));".utf8)
            .write(to: project.appendingPathComponent("test.js"))
        return team
    }

    /// The synthetic v2 store of P15A: two cancelled runs, one a retry, and one unknown future event.
    /// Test setup only, through the sqlite3 tool; the app itself never opens SQLite.
    func seed() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let teamJSON = try JSONSerialization.jsonObject(with: encoder.encode(team))
        func job(_ key: String, parent: Int?) throws -> String {
            let object: [String: Any] = ["project": project.path, "team": teamJSON, "key": key, "goal": "sum", "test": "test.js",
                                         "coordinated": true, "interactive": true, "rehearsal": false, "allow_paid": false,
                                         "parent": parent.map { $0 as Any } ?? NSNull()]
            return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                .replacingOccurrences(of: "'", with: "''")
        }
        let script = try String(contentsOf: root.appendingPathComponent("tests/fixtures/v2.sql"), encoding: .utf8) + """

        INSERT INTO runs(id,key,project,job,parent,status,phase,finished) VALUES
        (40,'old','\(project.path)','\(try job("old", parent: nil))',NULL,'cancelled','test',unixepoch()),
        (41,'retry','\(project.path)','\(try job("retry", parent: 40))',40,'cancelled','test',unixepoch());
        INSERT INTO events(run_id,phase,agent,kind,message) VALUES
        (40,'plan','Human','plan_approved','{"version":2}'),
        (40,'test','Core','tests_passed','{"digest":"prior","test":"test.js"}'),
        (41,'plan','Human','plan_approved','{"version":1}'),
        (41,'test','Core','future_observation','{"state":"unrecognized"}');
        VACUUM INTO '\(state.appendingPathComponent("core.sqlite3").path)';
        """
        try Self.run("/usr/bin/sqlite3", [home.appendingPathComponent("seed.sqlite3").path], input: script)
    }

    func userVersion() throws -> Int {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/sqlite3")
        p.arguments = ["-readonly", state.appendingPathComponent("core.sqlite3").path, "PRAGMA user_version;"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        while p.isRunning { usleep(10_000) }
        return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    /// Names, permissions and contents of every file under a project, as the P15A harness hashes them.
    func tree(_ url: URL) throws -> String {
        var hasher = SHA256()
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: url.path).sorted() {
            let path = url.appendingPathComponent(name)
            let attributes = try fm.attributesOfItem(atPath: path.path)
            hasher.update(data: Data(name.utf8))
            hasher.update(data: Data("\(attributes[.posixPermissions] ?? 0)".utf8))
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                hasher.update(data: Data(try tree(path).utf8))
            } else {
                hasher.update(data: try Data(contentsOf: path))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The normalized observation must equal the scenario file exactly: same keys, same values.
    func trace(_ id: String, _ observed: [String: Any]) throws { try Self.compare(root: root, id, observed) }

    static func compare(root: URL, _ id: String, _ observed: [String: Any]) throws {
        let url = root.appendingPathComponent("tests/scenarios/\(id).json")
        guard let data = try? Data(contentsOf: url) else {
            Issue.record("Missing scenario \(id): \(url.path)")
            return
        }
        let expected = try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let actual = try #require(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: observed)) as? NSDictionary)
        let keys = Set(expected.allKeys.compactMap { $0 as? String }), seen = Set(observed.keys)
        #expect(keys == seen, "\(id): fields \(seen.symmetricDifference(keys).sorted())")
        for key in keys.sorted() {
            #expect(expected[key] as? NSObject == actual[key] as? NSObject,
                    "\(id).\(key): expected \(expected[key] ?? "nil"), observed \(actual[key] ?? "nil")")
        }
    }
}
