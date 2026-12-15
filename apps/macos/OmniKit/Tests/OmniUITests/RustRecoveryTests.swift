import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// P6 against a disposable Core that is stopped mid-run. Rehearsal prompts no model.
@MainActor
struct RustRecoveryTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func interruptedRunRecoversIntoOneChild() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let base = URL(filePath: "/private/tmp").appendingPathComponent("recover-" + UUID().uuidString)
        let home = base.appendingPathComponent("core")
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        func serve() throws -> Process {
            let service = Process()
            service.executableURL = root.appendingPathComponent("target/debug/omni-core")
            service.arguments = ["serve"]
            service.environment = ["HOME": base.path, "OMNI_NATIVE_HOME": home.path]
            try service.run()
            return service
        }
        func connect() async throws -> RustCoreClient {
            for _ in 0..<150 {
                if let client = try? await RustCoreClient.connect(home: home) { return client }
                try await Task.sleep(for: .milliseconds(40))
            }
            return try await RustCoreClient.connect(home: home)
        }
        var service = try serve()
        defer { await service.stop() }
        var client = try await connect()
        #expect(client.health.supports("v1.recovery_status") && client.health.supports("v1.recover"))
        let team: [CoreIPC.Agent] = [
            .init(name: "Lead", role: .lead, provider: .codex),
            .init(name: "Worker", role: .worker, provider: .claude),
            .init(name: "QA", role: .reviewer, provider: .agy)
        ]
        try await client.saveTeam("Demo", team: team)
        let session = try await RustWindow.connect(["OMNI_NATIVE_PROJECT": base.path, "OMNI_NATIVE_PRESET": "Demo"], home: home)
        let model = session.model
        let watch = Task { await session.core.watch() }
        defer { watch.cancel() }
        await model.createRun(goal: "Khôi phục sau khi Core dừng", presetID: session.preset.id, mode: .rehearsal)
        try await until { model.run?.stage == .plan }
        let parent = try #require(model.desktop.flatMap { Int64($0.run.id) })

        // Active reconnect: a second window attaches to the live gate; nothing to recover.
        let other = try await RustWindow.connect(["OMNI_NATIVE_RUN_ID": String(parent)], home: home)
        try await until { other.model.desktop?.gate?.kind == "plan" }
        #expect(try await client.recoveryStatus(parent).state == "not_interrupted")
        #expect(model.desktop?.sessionRecovery == nil)

        // Crash at the plan gate. Restart marks the run interrupted and dispatches nothing.
        #expect(await service.stop())
        service = try serve()
        client = try await connect()
        try await until { model.desktop?.status == "interrupted" && model.desktop?.sessionRecovery != nil }
        let status = try #require(model.desktop?.sessionRecovery)
        #expect(status.isAvailable && status.pendingGate == "plan" && status.interactive == true)
        #expect(model.desktop?.gate == nil)
        // Stale parent actions are refused; nothing recovers without an explicit request.
        await model.approvePlan()
        #expect(model.commandError != nil)
        model.showsCommandError = false
        #expect(try await client.history().count == 1)

        // With Core down nothing is sent, so no key is spent and no child exists.
        #expect(await service.stop())
        await session.workspace.recoverSession()
        model.showsCommandError = false
        #expect(client.recoveryKeys.key(for: parent) == nil)
        service = try serve()
        client = try await connect()
        try await until { model.desktop?.status == "interrupted" && model.desktop?.sessionRecovery?.isAvailable == true }
        #expect(try await client.history().count == 1)

        // A lost reply: the key was saved and Core created the child, but the app never heard back.
        let key = client.recoveryKeys.reserve(for: parent)
        let created = try await client.recover(parent, key: key)
        #expect(!created.replayed)
        // The next request follows recovered_id instead of creating a second child.
        await session.workspace.recoverSession()
        try await until { model.desktop?.run.id == String(created.id) && model.conversation?.parent == parent }
        let child = created.id
        #expect(client.recoveryKeys.key(for: parent) == nil)
        let replay = try await client.recover(parent, key: key)
        #expect(replay.replayed && replay.id == child)
        await #expect(throws: (any Error).self) { try await client.recover(parent, key: "recover-other-key") }
        #expect(try await client.history().count == 2)

        // The child starts fresh: its own cursor, a plan at version 1 and no parent gate or chat.
        try await until { model.desktop?.gate?.kind == "plan" }
        #expect(model.desktop?.gate?.version == 1 && model.desktop?.sessionRecovery == nil)
        #expect(model.conversation?.runID == child && model.conversation?.items.isEmpty == true)
        await #expect(throws: (any Error).self) {
            try await session.workspace.session.submitPlan(runID: String(parent), version: 1)
        }
        // The parent now points at its child; opening it offers the child, not a second recovery.
        let parentStatus = try await client.recoveryStatus(parent)
        #expect(parentStatus.state == "recovered" && parentStatus.recoveredId == child)

        // The child can itself be interrupted and recovered once.
        #expect(await service.stop())
        service = try serve()
        client = try await connect()
        try await until { model.desktop?.status == "interrupted" && model.desktop?.sessionRecovery?.isAvailable == true }
        // A key saved earlier (say, before the app quit) is the one sent.
        let saved = client.recoveryKeys.reserve(for: child)
        await session.workspace.recoverSession()
        try await until { model.conversation?.parent == child }
        let grandchild = try #require(model.desktop.flatMap { Int64($0.run.id) })
        #expect(grandchild != child && grandchild != parent)
        #expect(try await client.recover(child, key: saved).replayed)

        // Cancellation is not recoverable.
        _ = try await client.control(.cancel, runID: grandchild)
        try await until { model.desktop?.status == "cancelled" }
        #expect(try await client.recoveryStatus(grandchild).isAvailable == false)
        #expect(model.desktop?.sessionRecovery == nil)
    }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }
}
