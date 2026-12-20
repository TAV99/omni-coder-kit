import Darwin
import Foundation
import Testing
@testable import OmniCore

/// I3: the four worker policies of native/WORKER-IPC.md against a real Core with the P15 CLI doubles.
/// Each run stops at the plan gate and is cancelled; no worker edits a file. Run with a private
/// OMNI_CONTRACT_NATIVE through native/test-swift-contract.sh.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustWorkerPolicyTests {
    private func example(_ name: String) throws -> CoreIPC.ExecutionPolicy {
        try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, try WorkerFixtures.object(name))
    }

    private func canonical(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else { throw IPCError.invalidRequest }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test func healthIsPassiveAndPinsComeOnlyFromAnExplicitCheck() async throws {
        let f = try P15Fixture()
        let client = try await f.launch(legacy: false)
        let published = try WorkerFixtures.decode(CoreIPC.WorkerCapabilities.self, try WorkerFixtures.object("worker-capabilities.json"))
        #expect(client.health.workerCapabilities == published)
        #expect(!client.health.workerCapabilitiesMalformed)
        let support = client.workerSupport
        #expect(support.isolated && support.workerTools && support.workerArtifacts && support.note == nil)
        // Connecting and reading health start no CLI.
        #expect(f.launches(".codex") + f.launches(".claude") + f.launches(".gemini") == 0)
        let rows = try await client.probe()
        let check = WorkerPinCheck(pid: client.health.pid, providers: rows, support: support)
        #expect(check.pins == ["codex": "offline 1.0", "claude": "offline 1.0", "agy": "offline 1.0"])
        #expect(check.rows.allSatisfy { $0.detail.contains("unchecked") }, "a version match says nothing about sign-in or quota")
        // A new connection gets fresh support and does not inherit the check.
        await f.interrupt()
        let again = try await f.launch(legacy: false)
        #expect(!check.isCurrent(for: again.health))
        #expect(again.workerSupport == support)
        await f.stop()
    }

    /// Both results at the gate (run and snapshot), every carrier, an identical replay and a reopen.
    @Test(arguments: WorkerFixtures.policies)
    func policyIsReviewedAtThePlanGateAndCancelled(_ name: String) async throws {
        let f = try P15Fixture()
        var client = try await f.launch()
        let policy = try example(name)
        #expect(client.workerSupport.issues(policy, team: f.team).isEmpty)
        var draft = RunDraft(goal: "sum", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        draft.executionPolicy = policy
        #expect(draft.problems.isEmpty)
        let key = String(name.dropLast(".json".count))
        let job = try draft.job(key: key, project: f.project)
        let id = try await f.start(client, job)
        let gate = try await f.gate(client, id, "plan")
        let reviewed = try #require(gate.executionPolicy)
        #expect(policy.matchesReview(reviewed))
        #expect(reviewed.isRepresentable && reviewed.unrecognized.isEmpty)
        let snapshot = try await client.snapshot(id)
        #expect(snapshot.run.executionPolicy == reviewed)
        #expect(snapshot.graph?.executionPolicy == reviewed)
        #expect(try await client.run(id).executionPolicy == reviewed)
        #expect(try await client.graph(id).executionPolicy == reviewed)
        #expect(try await client.executionReport(id).executionPolicy == reviewed)
        if reviewed.usesWorktrees {
            let pending = try await client.taskWorkspaces(id)
            #expect(pending.enabled && pending.items.isEmpty)
        }
        // An uncertain submission is retried with the same key and request; an edited one needs a new key.
        let replay = try await client.start(job)
        #expect(replay.replayed && replay.id == id)
        var edited = policy
        edited.maxParallel = 1
        draft.executionPolicy = edited
        let changed = try draft.job(key: key, project: f.project)
        await #expect(throws: (any Error).self) { _ = try await client.start(changed) }
        try await f.cancel(client, id)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0, "no worker ran before approval")
        await f.interrupt()
        client = try await f.launch()
        #expect(try await client.snapshot(id).run.executionPolicy == reviewed)
        #expect(try await client.history().count == 1)
        await f.stop()
    }

    /// Retry and recovery resend the stored policy only on a connection that accepts all of it.
    @Test func retryKeepsTheReviewedPolicyAndOlderConnectionsOnlyRead() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        var draft = RunDraft(goal: "sum", preset: "Team", team: f.team, mode: .coordinate, test: "test.js")
        draft.executionPolicy = try example("worker-artifacts.json")
        let id = try await f.start(client, try draft.job(key: "parent", project: f.project))
        _ = try await f.gate(client, id, "plan")
        try await f.cancel(client, id)
        let run = try await client.run(id)

        // An older client of the same journal: the run still decodes, but nothing is resent.
        let older = WorkerSupport(executionPolicy: true, taskWorktrees: true)
        #expect(!older.issues(try #require(run.executionPolicy), team: run.team).isEmpty)
        #expect(throws: IPCError.self) {
            try RustSession.retryJob(for: run, key: "old", shareHandoff: false, questions: false, support: older)
        }
        #expect(try await client.history().count == 1)

        let job = try RustSession.retryJob(for: run, key: "child", shareHandoff: false, questions: false,
                                           support: client.workerSupport)
        let child = try await f.start(client, job)
        let gate = try await f.gate(client, child, "plan")
        #expect(gate.executionPolicy == run.executionPolicy)
        #expect(try await client.run(child).parent == id)
        try await f.cancel(client, child)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        await f.stop()
    }

    /// Team route and proposal carry only the approved policy; the returned assembly is checked with its
    /// own team before `v1.design_start_plan`, and the run still stops at its own plan gate.
    @Test @MainActor func assemblyIsVerifiedBeforeThePlanStarts() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        try await client.saveTeam("Team", team: f.team)
        let session = DiscoverySession(client: client, project: try canonical(f.project), pollInterval: .milliseconds(40))
        _ = try #require(await session.openThread(provider: .codex))
        #expect(await session.sendText("Plan the sum"))
        _ = try await session.waitUntilSettled()
        #expect(await session.editDesign(CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is three")))
        let digest = try #require(session.snapshot?.design?.digest)
        #expect(await session.decideDesign(digest: digest, decision: .approve))

        // Pins that leave AGY uncovered: Core accepts the preview, the app refuses to start it.
        var partial = try example("worker-tools.json")
        partial.workerTools?.versions = ["claude": "offline 1.0"]
        #expect(await session.proposeTeam(preset: "Team", test: "test.js", workers: ["Backend", "Frontend"],
                                          executionPolicy: partial, key: "partial"))
        let uncovered = try #require(session.snapshot?.assembly)
        #expect(partial.matchesReview(uncovered.executionPolicy))
        #expect(await session.startPlan(assemblyDigest: uncovered.digest) == nil)
        #expect(session.problem?.contains("Antigravity CLI") == true)
        #expect(try await client.history().isEmpty)

        let isolated = try example("isolated.json")
        let rule = CoreIPC.TeamRouteRule(specialty: "Chính", prefer: ["Backend", "Frontend"], paths: nil)
        #expect(await session.routeTeam(preset: "Team", test: "test.js", routing: [rule], executionPolicy: isolated, key: "route"))
        #expect(isolated.matchesReview(session.snapshot?.assembly?.executionPolicy))

        let full = try example("worker-artifacts.json")
        #expect(await session.proposeTeam(preset: "Team", test: "test.js", workers: ["Backend", "Frontend"],
                                          executionPolicy: full, key: "full"))
        let assembly = try #require(session.snapshot?.assembly)
        #expect(full.matchesReview(assembly.executionPolicy))
        #expect(client.workerSupport.issues(try #require(assembly.executionPolicy), team: assembly.team).isEmpty)
        let id = try #require(await session.startPlan(assemblyDigest: assembly.digest))
        let gate = try await f.gate(client, id, "plan")
        #expect(full.matchesReview(gate.executionPolicy))
        try await f.cancel(client, id)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        await f.stop()
    }
}
