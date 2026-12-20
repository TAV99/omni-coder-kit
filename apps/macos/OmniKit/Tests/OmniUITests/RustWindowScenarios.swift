import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// P15B window checks over the real private fixture socket, without launching a GUI:
/// two windows on one run, a stale decision, a detached service, a send whose outcome is
/// unknown, restored history and the recovered child selected in place of its parent.
extension RustWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func p15WindowsShareOneRunThroughDetachAndRecovery() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let base = URL(filePath: "/private/tmp").appendingPathComponent("p15w-" + UUID().uuidString)
        let home = base.appendingPathComponent("state")
        let project = base.appendingPathComponent("project")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        for sub in [".codex", ".claude", ".gemini", ".local/bin", "project", "state", "tmp"] {
            try fm.createDirectory(at: base.appendingPathComponent(sub), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        // The same offline provider doubles as P15A, compiled from the Core checkout.
        let bin = base.appendingPathComponent(".local/bin")
        let cc = Process()
        cc.executableURL = URL(filePath: "/usr/bin/cc")
        cc.arguments = ["-DP15", "-I", root.appendingPathComponent("tests/fixtures").path,
                        root.appendingPathComponent("tests/fixtures/recovery.c").path, "-o", bin.appendingPathComponent("codex").path]
        try cc.run()
        while cc.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        try #require(cc.terminationStatus == 0)
        for name in ["claude", "agy"] { try fm.copyItem(at: bin.appendingPathComponent("codex"), to: bin.appendingPathComponent(name)) }
        for name in ["codex", "claude", "agy"] {
            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bin.appendingPathComponent(name).path)
        }
        for (path, content) in ["a.js": "// BASE_A", "b.js": "// BASE_B",
                                "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));"] {
            try Data(content.utf8).write(to: project.appendingPathComponent(path))
        }
        func serve() throws -> Process {
            let p = Process()
            p.executableURL = root.appendingPathComponent("target/debug/omni-core")
            p.arguments = ["serve"]
            p.currentDirectoryURL = base
            p.environment = ["OMNI_LEGACY_WORKERS": "1", "HOME": base.path, "OMNI_NATIVE_HOME": home.path,
                             "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
            try p.run()
            return p
        }
        func ready() async throws -> RustCoreClient {
            for _ in 0..<150 {
                if let client = try? await RustCoreClient.connect(home: home) { return client }
                try await Task.sleep(for: .milliseconds(40))
            }
            return try await RustCoreClient.connect(home: home)
        }
        var service = try serve()
        defer { if service.isRunning { kill(service.processIdentifier, SIGKILL) } }
        let client = try await ready()

        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.fallbackWorkers = ["Backend"]
        let team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), backend, frontend,
                    CoreIPC.Agent(name: "Review", role: .reviewer, provider: .codex)]
        let job = try CoreIPC.Job(key: "windows", project: project, goal: "sum", team: team,
                                  mode: .coordinate(test: "test.js"), interactive: true, manualRecovery: true)
        let parent = try await client.start(job).id

        // Two windows attach to the same run, as a detached run window would.
        let a = try await RustWindow.connect(["OMNI_NATIVE_RUN_ID": String(parent)], home: home)
        let b = try await RustWindow.connect(["OMNI_NATIVE_RUN_ID": String(parent)], home: home)
        let watchA = Task { await a.core.watch() }
        let watchB = Task { await b.core.watch() }
        defer { watchA.cancel(); watchB.cancel() }
        try await until { a.model.desktop?.gate?.kind == "plan" && b.model.desktop?.gate?.kind == "plan" }

        // Composer: open, nothing unsent, a send lands once and the other window reads it from Core.
        let thread = try #require(a.model.desktop?.conversation)
        #expect(thread.canSend && thread.unsent == nil && a.model.canSendCommands)
        #expect(await a.model.sendChat("remember-lotus"))
        try await until(seconds: 30) { a.model.desktop?.conversation?.items.first?.answer == "blue-42" }
        try await b.core.refresh()
        try await until { b.model.desktop?.conversation?.items.map(\.answer) == ["blue-42"] }
        let answered = try #require(b.model.desktop?.conversation?.items.first)
        #expect(ChatItemRow.delivery(answered.state) == "Đã trả lời")

        // Two windows race the same plan decision. Core keeps one; the stale one is shown, not retried.
        await a.model.approvePlan(version: 1)
        #expect(a.model.commandError == nil)
        await b.model.approvePlan(version: 1)
        #expect(b.model.commandError != nil)
        try await until(seconds: 30) { a.model.desktop?.gate?.kind == "recovery" }
        let approvals = try await client.events(after: CoreIPC.Cursor(runID: parent), through: client.snapshot(parent))
            .filter { $0.kind == "plan_approved" }
        #expect(approvals.count == 1)

        // Detach: the service goes away mid-gate. A send's outcome is unknown, so the composer holds it.
        kill(service.processIdentifier, SIGKILL)
        while service.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        try await until { a.model.store.connection != .connected }
        #expect(!a.model.canSendCommands)
        #expect(await a.model.sendChat("recall-it") == false)
        try await until { a.model.desktop?.conversation?.unsent?.problem != nil }
        #expect(a.model.desktop?.conversation?.unsent?.text == "recall-it")

        // Restart. The run was interrupted, so Core refuses the resend and the key is spent.
        service = try serve()
        let restarted = try await ready()
        try await until(seconds: 20) { a.model.store.connection == .connected && a.model.desktop?.status == "interrupted" }
        #expect(await a.model.sendChat("recall-it") == false)
        try await until { a.model.desktop?.conversation?.unsent == nil }
        let closed = try #require(a.model.desktop?.conversation)
        #expect(!closed.canSend && closed.items.count == 1)
        #expect(ChatComposer.closed(closed.status) == "Run không còn chạy nên không nhận tin mới. Hội thoại vẫn đọc được.")
        #expect(try await restarted.conversation(parent).items.count == 1)

        // Recovery selects the child in this window. The other window keeps the parent until asked.
        try await until { a.model.desktop?.sessionRecovery?.isAvailable == true }
        await b.workspace.loadHistory(reset: true)
        #expect(b.workspace.history.map(\.id) == [parent])
        await a.workspace.recoverSession()
        #expect(a.model.commandError == nil)
        try await until(seconds: 20) { a.model.run?.id != String(parent) && a.model.desktop?.gate?.kind == "plan" }
        let child = try #require(a.model.run.flatMap { Int64($0.id) })
        #expect(try await restarted.run(child).parent == parent)
        #expect(a.model.desktop?.facts.parent == parent)
        try await b.core.refresh()
        // The parent's cursor did not move, yet a refresh must show the recovery and offer no new one.
        try await until { b.model.desktop?.sessionRecovery?.state == "recovered" }
        #expect(b.model.run?.id == String(parent))
        #expect(b.model.desktop?.sessionRecovery?.recoveredId == child)
        #expect(b.model.desktop?.sessionRecovery?.isAvailable == false)
        // P15C: a run another window started reaches this window's sidebar without a relaunch.
        await b.workspace.refreshHistory()
        #expect(b.workspace.history.map(\.id) == [child, parent])
        // Opening the child from the other window reuses it, never a new one.
        await b.workspace.recoverSession()
        try await until { b.model.run?.id == String(child) }
        #expect(try await restarted.history().count == 2)
        _ = try? await restarted.control(.cancel, runID: child)
        #expect(await service.stop())
    }

    private func until(seconds: Int = 15, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }
}
