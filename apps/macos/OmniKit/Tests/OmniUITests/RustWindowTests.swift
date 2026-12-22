import Foundation
import OmniCore
import Testing
@testable import OmniUI

@MainActor
struct RustWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func windowCommandsUseRustAndReattach() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let base = URL(filePath: "/private/tmp").appendingPathComponent("window-" + UUID().uuidString)
        let home = base.appendingPathComponent("core")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        let service = Process()
        service.executableURL = root.appendingPathComponent("target/debug/omni-core")
        service.arguments = ["serve"]
        service.environment = ["HOME": base.path, "OMNI_NATIVE_HOME": home.path]
        try service.run()
        defer { await service.stop() }
        for _ in 0..<100 where !fm.fileExists(atPath: home.appendingPathComponent("core.sock").path) {
            try await Task.sleep(for: .milliseconds(40))
        }
        let client = try await RustCoreClient.connect(home: home)
        try await client.saveTeam("Demo", team: [
            .init(name: "Lead", role: .lead, provider: .codex),
            .init(name: "Worker", role: .worker, provider: .claude),
            .init(name: "QA", role: .reviewer, provider: .agy)
        ])
        let session = try await RustWindow.connect(["OMNI_NATIVE_PROJECT": base.path, "OMNI_NATIVE_PRESET": "Demo"], home: home)
        let model = session.model
        let watch = Task { await session.core.watch() }
        defer { watch.cancel() }
        await model.createRun(goal: "Offline rehearsal", presetID: session.preset.id, mode: .rehearsal)
        try #require(model.commandError == nil)
        try await until { model.run?.stage == .plan }
        #expect(model.store.desktop?.reviewer == "QA")
        #expect(model.tasks.map(\.id) == ["Worker"])
        await model.sendLeadMessage("What comes next?")
        await model.requestPlanChange(note: "Add tests")
        try await until { model.run?.planVersion == 2 && model.run?.stage == .plan }
        // Chat stays in the Lead tab. Activity comes from Core's timeline, which omits chat text.
        #expect(model.desktop?.lead.contains { $0.question == "What comes next?" } == true)
        #expect(!model.store.log.contains { $0.text.contains("What comes next?") })
        #expect(model.store.log.contains { $0.actor == .you && $0.text == "Bạn yêu cầu sửa kế hoạch v1" })
        let id = try #require(model.run?.id)
        let other = try await RustWindow.connect(["OMNI_NATIVE_RUN_ID": id], home: home)
        try await until { other.model.run?.planVersion == 2 }
        await other.model.approvePlan()
        try await until { model.store.desktop?.status == "awaiting_human" }
        #expect(model.store.desktop?.candidateDigest == nil)
        #expect(model.store.missedEvents == 0)
        #expect(model.store.reviews["Worker"]?.verdict == .pass)
        // P9: independent rehearsal cards, one per assignment plus the reviewer, with no observed provider.
        try await until { model.desktop?.agents?.cards.map(\.cardId) == ["worker:Worker", "reviewer:review"] }
        let worker = try #require(model.desktop?.agents?.cards.first)
        #expect(worker.owner == "Worker" && worker.attempts.allSatisfy { $0.provider == nil })
        #expect(other.model.desktop?.agents?.runID == model.desktop?.agents?.runID)
        #expect(try await client.history().count == 1)
    }

    /// Project opening, saved team, explicit mode, a second window, a killed and restarted
    /// disposable service, then an explicit parent retry. Rehearsals never contact a provider.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func projectWindowSurvivesServiceRestartWithoutDispatch() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let base = URL(filePath: "/private/tmp").appendingPathComponent("restart-" + UUID().uuidString)
        let home = base.appendingPathComponent("core")
        let project = base.appendingPathComponent("project")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        func serve() throws -> Process {
            let service = Process()
            service.executableURL = root.appendingPathComponent("target/debug/omni-core")
            service.arguments = ["serve"]
            service.environment = ["HOME": base.path, "OMNI_NATIVE_HOME": home.path]
            try service.run()
            return service
        }
        func ready() async throws -> RustCoreClient {
            for _ in 0..<150 {
                if let client = try? await RustCoreClient.connect(home: home) { return client }
                try await Task.sleep(for: .milliseconds(40))
            }
            return try await RustCoreClient.connect(home: home)
        }
        var service = try serve()
        defer { await service.stop() }
        let client = try await ready()
        try await client.saveTeam("Demo", team: [
            .init(name: "Lead", role: .lead, provider: .codex),
            .init(name: "Worker", role: .worker, provider: .claude),
            .init(name: "QA", role: .reviewer, provider: .agy)
        ])
        let first = try await RustWindow.open(project, home: home)
        let watch = Task { await first.core.watch() }
        defer { watch.cancel() }
        await first.workspace.reload()
        #expect(first.workspace.teams == ["Demo"] && first.model.run == nil)
        let team = try #require(await first.workspace.team(named: "Demo"))
        var draft = RunDraft(goal: "Offline restart", preset: "Demo", team: team, mode: .develop)
        #expect(!draft.problems.isEmpty)
        #expect(await first.workspace.createRun(draft) == false)
        // Only an accepted run is remembered for the next sheet.
        #expect(RunDefaults.load(project: first.workspace.canonicalProject) == nil)
        draft.mode = .rehearse
        #expect(await first.workspace.createRun(draft))
        try await until { first.model.run?.stage == .plan }
        let id = try #require(first.model.run?.id)
        let numeric = try #require(Int64(id))
        #expect(first.model.desktop?.facts.mode == .rehearse)
        #expect(first.workspace.groups.first?.project == first.workspace.canonicalProject)
        #expect(first.workspace.groups.first?.runs.map(\.id) == [numeric])
        // P15C: Core refuses a second active run. The open sheet shows why, and the window's
        // alert does not repeat it once the sheet closes.
        #expect(await first.workspace.createRun(draft) == false)
        let refusal = try #require(CoreNewRunSheet.takeRefusal(from: first.model))
        #expect(refusal.contains("Run đang hoạt động"))
        #expect(first.model.commandError == nil)
        #expect(CoreNewRunSheet.takeRefusal(from: first.model) == nil)

        let second = try await RustWindow.open(project, home: home)
        // The second window restores the same run and its gate from Core.
        try await until { second.model.run?.id == id && second.model.desktop?.gate?.kind == "plan" }
        let before = try await client.snapshot(numeric)
        let started = try await client.events(after: CoreIPC.Cursor(runID: numeric), through: before)
            .filter { $0.kind == "task_started" || $0.kind == "assignment" }.count

        #expect(await service.stop())
        try await until { first.model.store.connection != .connected }
        service = try serve()
        let restarted = try await ready()
        try await until { first.model.store.connection == .connected && first.model.desktop?.status == "interrupted" }
        try await second.core.refresh()
        try await until { second.model.desktop?.status == "interrupted" }
        let latest = try await restarted.snapshot(numeric)
        let after = try await restarted.events(after: CoreIPC.Cursor(runID: numeric), through: latest)
        #expect(after.filter { $0.kind == "task_started" || $0.kind == "assignment" }.count == started)
        #expect(try await restarted.history().count == 1)
        #expect(first.model.desktop?.facts.canRetry == true)

        await first.workspace.retryRun(shareHandoff: false)
        #expect(first.model.commandError == nil)
        try await until { first.model.run?.id != id && first.model.run?.stage == .plan }
        let retry = try #require(first.model.run.flatMap { Int64($0.id) })
        #expect(try await restarted.run(retry).parent == numeric)
        #expect(first.model.desktop?.facts.parent == numeric)
        // Switching back shows the parent; a late refresh of the retry never takes over the selection.
        await first.workspace.open(run: numeric)
        try await Task.sleep(for: .milliseconds(700))
        #expect(first.model.run?.id == id)
        _ = try? await restarted.control(.cancel, runID: retry)
    }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }
}
