import Darwin
import Foundation
import Testing
@testable import OmniCore

/// Lead P4 Parts B & C: real Core contract tests for passive `v1.provider_registry`,
/// deterministic `v1.team_route`, `worker_questions` capability gating & digest separation,
/// live `v1.snapshot.worker_questions`, `v1.worker_dialogue`, and `v1.worker_answer`.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustWorkerDialogueTests {
    private struct SamplePair: Decodable {
        struct WireRequest: Decodable { let method: String; let params: JSONValue }
        struct WireResponse: Decodable {
            struct Failure: Decodable { let code: Int; let message: String }
            let result: JSONValue?
            let error: Failure?
        }
        let `case`: String
        let request: WireRequest
        let response: WireResponse
    }

    private func decodeResult<T: Decodable>(_ value: JSONValue?, as type: T.Type) throws -> T {
        let unwrapped = try #require(value)
        let data = try JSONEncoder().encode(unwrapped)
        return try RPC.decoder().decode(type, from: data)
    }

    private func canonical(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else { throw IPCError.invalidRequest }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func settled(_ client: RustCoreClient, thread: Int64,
                         timeout: Duration = .seconds(15)) async throws -> CoreIPC.DiscoverySnapshot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.discoveryRead(thread: thread, limit: 10)
            if !snap.pending { return snap }
            try await Task.sleep(for: .milliseconds(40))
        }
        let final = try await client.discoveryRead(thread: thread, limit: 10)
        try #require(!final.pending)
        return final
    }

    /// Decode all worker dialogue pairs in `continuity.json` plus `profiles`/`route` in `design-team.json`.
    @Test func decodesWorkerDialogueAndRegistrySamplePairs() throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))

        let continuity = try JSONDecoder().decode(
            [SamplePair].self,
            from: Data(contentsOf: root.appendingPathComponent("tests/lead/continuity.json"))
        )
        var dialoguePairs = 0
        for pair in continuity {
            switch pair.request.method {
            case "v1.worker_dialogue":
                let page = try decodeResult(pair.response.result, as: CoreIPC.WorkerDialoguePage.self)
                #expect(page.id == 2 && page.throughSeq >= 34)
                if pair.case == "question" {
                    #expect(page.items.map(\.kind) == ["worker_question", "worker_escalated"])
                } else if pair.case == "dialogue" {
                    #expect(page.items.map(\.kind) == ["worker_question", "worker_escalated", "worker_answer"])
                    #expect(page.items.last?.answers?.first?.selected == ["one"])
                }
                dialoguePairs += 1
            case "v1.worker_answer":
                if let err = pair.response.error {
                    #expect(err.code == -32000 && err.message.contains("Stale"))
                } else {
                    let receipt = try decodeResult(pair.response.result, as: CoreIPC.WorkerAnswerReceipt.self)
                    #expect(receipt.id == 2 && receipt.taskId == "a" && receipt.turnId == 1 && receipt.requestId == "w1")
                    #expect(receipt.accepted)
                    if pair.case == "answer" { #expect(!receipt.replayed) }
                    if pair.case == "receipt" { #expect(receipt.replayed) }
                }
                dialoguePairs += 1
            default:
                break
            }
        }
        #expect(dialoguePairs == 5)

        let designTeam = try JSONDecoder().decode(
            [SamplePair].self,
            from: Data(contentsOf: root.appendingPathComponent("tests/lead/design-team.json"))
        )
        let profilesPair = try #require(designTeam.first { $0.case == "profiles" })
        let registry = try decodeResult(profilesPair.response.result, as: CoreIPC.ProviderRegistry.self)
        #expect(registry.thread == 1 && registry.preset == "Pool" && registry.leadMatches)
        #expect(registry.localTools == "lead_opt_in" && !registry.providerTools && registry.sampleLimit == 512)
        #expect(registry.structuredOutput == "core_validated" && registry.profiles.count == 4)
        #expect(registry.profiles[0].primary.authEvidence == "unknown" && registry.profiles[0].primary.isDefaultModel)
        #expect(registry.profiles[1].primary.leadPreview)
    }

    /// Verifies exact wire JSON shape for `v1.worker_answer` and capability gating before opt-in.
    @Test func workerAnswerWireEncodingAndCapabilityGating() async throws {
        let params = RustCoreClient.WorkerAnswerParams(
            id: 42, taskId: "api_route", turnId: 3, requestId: "w3",
            key: "answer-42-3",
            answers: [CoreIPC.QuestionAnswer(id: "method", selected: ["one"])]
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(params)
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["id"] as? Int == 42)
        #expect(obj["task_id"] as? String == "api_route")
        #expect(obj["turn_id"] as? Int == 3)
        #expect(obj["request_id"] as? String == "w3")
        #expect(obj["key"] as? String == "answer-42-3")
        let answers = try #require(obj["answers"] as? [[String: Any]])
        #expect(answers.count == 1 && answers[0]["id"] as? String == "method" && answers[0]["selected"] as? [String] == ["one"])

        // Capability gate: missing `v1.worker_answer` blocks `worker_questions: true` on `team_route` & `team_propose`.
        let partialHealth = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"0.1.0","methods":["v1.team_propose","v1.team_route","v1.worker_dialogue"]}"#.utf8
        ))
        let partial = RustCoreClient(health: partialHealth, home: URL(filePath: "/private/tmp/unused"))
        #expect(!partial.supportsWorkerQuestions)
        await #expect(throws: IPCError.unsupported("v1.worker_dialogue")) {
            _ = try await partial.teamRoute(
                thread: 1, version: 3, key: "r1", preset: "Pool", test: "test.js",
                routing: [CoreIPC.TeamRouteRule(specialty: "API", prefer: ["Backend"])],
                workerQuestions: true
            )
        }
    }

    private func launchWithIsolatedPath(_ f: P15Fixture) async throws -> (Process, RustCoreClient) {
        let p = Process()
        p.executableURL = f.root.appendingPathComponent("target/debug/omni-core")
        p.arguments = ["serve"]
        p.currentDirectoryURL = f.home
        p.environment = [
            "HOME": f.home.path,
            "OMNI_LEGACY_WORKERS": "1", // P15 passive routing contract
            "OMNI_NATIVE_HOME": f.state.path,
            "PATH": f.home.appendingPathComponent(".local/bin").path + ":/usr/bin:/bin",
        ]
        try p.run()
        for _ in 0..<150 {
            if let client = try? await RustCoreClient.connect(home: f.state),
               client.health.pid == Int(p.processIdentifier) {
                return (p, client)
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        return (p, try await RustCoreClient.connect(home: f.state))
    }

    /// Passive `v1.provider_registry` (unknown auth, missing executable, default model, past quota,
    /// rejected sign-in, changed preset, fallback CLI, zero provider launches) and deterministic
    /// `v1.team_route` (no new grants, digest changes when opting into `worker_questions`, P8 independent).
    @Test func passiveProviderRegistryAndTeamRouteSpendZeroProviderCalls() async throws {
        // Verify decoding of past quota and rejected sign-in observations without active probing.
        let observedJSON = Data(#"""
        {"provider":"codex","model":"gpt-5","installed":true,"auth_evidence":"auth_required","auth_at":1700000010,
         "quota":{"provider":"codex","observed_at":1700000000,"reset_at":1700000120},
         "responses":0,"failures":2,"elapsed_ms":420,"last_outcome":"auth_required","last_at":1700000010,
         "lead_preview":false,"blocked":"auth_required"}
        """#.utf8)
        let observedTarget = try RPC.decoder().decode(CoreIPC.ProviderTarget.self, from: observedJSON)
        #expect(observedTarget.authEvidence == "auth_required" && observedTarget.blocked == "auth_required")
        #expect(observedTarget.quota?.resetAt == 1_700_000_120 && observedTarget.failures == 2)
        #expect(ProviderRegistryText.blockedReason(observedTarget.blocked) != nil)

        let f = try P15Fixture()
        try f.seedCatalog("agy", models: ["alternate"])
        let (service, client) = try await launchWithIsolatedPath(f)
        defer {
            if service.isRunning { kill(service.processIdentifier, SIGTERM) }
        }
        let project = try canonical(f.project)

        #expect(client.supportsProviderRegistry && client.supportsTeamRoute && client.supportsWorkerQuestions)

        var team = f.team
        team[0].fallbackClis = [CoreIPC.FallbackCLI(provider: .agy, model: "alternate")]
        try await client.saveTeam("Pool", team: team)

        let opened = try await client.discoveryOpen(project: project, provider: .codex, key: "reg-open")
        let t = opened.thread
        _ = try await client.discoverySend(thread: t, version: 0, key: "reg-chat", text: "Hello")
        _ = try await settled(client, thread: t)
        _ = try await client.designEdit(thread: t, version: 1, key: "reg-edit",
                                        design: CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is 3"))
        let edited = try await settled(client, thread: t)
        _ = try await client.designDecide(thread: t, version: edited.version, key: "reg-approve",
                                          digest: try #require(edited.design?.digest), decision: .approve)
        let approved = try await settled(client, thread: t)
        let launchesBeforeRegistry = f.launches(".codex")

        // 1. Fresh passive inventory: unknown auth, default model, installed executables, 0 launches.
        let reg1 = try await client.providerRegistry(thread: t, preset: "Pool")
        #expect(reg1.leadMatches && reg1.profiles.count == 4)
        #expect(reg1.profiles[0].primary.authEvidence == "unknown")
        #expect(reg1.profiles[0].primary.isDefaultModel && reg1.profiles[0].primary.installed)
        #expect(reg1.profiles[0].fallbackClis.first?.installed == true)
        #expect(reg1.profiles[1].primary.quota == nil && reg1.profiles[1].primary.blocked == nil)

        // 2. Temporarily remove `agy` executable under isolated PATH to verify `missing_cli` with zero launches.
        let agyBin = f.home.appendingPathComponent(".local/bin/agy")
        let agyHidden = f.home.appendingPathComponent(".local/bin/agy.hidden")
        try FileManager.default.moveItem(at: agyBin, to: agyHidden)
        defer { try? FileManager.default.moveItem(at: agyHidden, to: agyBin) }
        let regMissing = try await client.providerRegistry(thread: t, preset: "Pool")
        let frontendMissing = try #require(regMissing.profiles.first { $0.name == "Frontend" })
        #expect(!frontendMissing.primary.installed && frontendMissing.primary.blocked == "missing_cli")
        try FileManager.default.moveItem(at: agyHidden, to: agyBin)

        // 3. Changing preset grant refreshes inventory and rejects obsolete route paths (never creates grants).
        team[1].scope = "changed.js"
        try await client.saveTeam("Pool", team: team)
        let regChanged = try await client.providerRegistry(thread: t, preset: "Pool")
        #expect(regChanged.profiles[1].scope == "changed.js")

        await #expect(throws: Error.self) {
            _ = try await client.teamRoute(
                thread: t, version: approved.version, key: "stale-path",
                preset: "Pool", test: "test.js",
                routing: [CoreIPC.TeamRouteRule(specialty: "API", prefer: ["Frontend", "Backend"], paths: ["a.js"])]
            )
        }

        // Valid route selects Backend (skipping Frontend with "outside grant"), matches P3 team_propose grants,
        // and toggling `worker_questions` produces a distinct assembly digest.
        _ = try await client.teamRoute(
            thread: t, version: approved.version, key: "route-off",
            preset: "Pool", test: "test.js",
            routing: [CoreIPC.TeamRouteRule(specialty: "API", prefer: ["Frontend", "Backend"], paths: ["changed.js"])],
            workerQuestions: false
        )
        let routedOff = try await settled(client, thread: t)
        let offAssembly = try #require(routedOff.assembly)
        #expect(offAssembly.reason.contains("outside grant"))
        #expect(offAssembly.team.map(\.name) == ["Lead", "Backend", "Review"])
        #expect(offAssembly.workerQuestions == nil || offAssembly.workerQuestions == false)

        _ = try await client.teamRoute(
            thread: t, version: routedOff.version, key: "route-on",
            preset: "Pool", test: "test.js",
            routing: [CoreIPC.TeamRouteRule(specialty: "API", prefer: ["Frontend", "Backend"], paths: ["changed.js"])],
            workerQuestions: true
        )
        let routedOn = try await settled(client, thread: t)
        let onAssembly = try #require(routedOn.assembly)
        #expect(onAssembly.workerQuestions == true)
        #expect(onAssembly.digest != offAssembly.digest)

        // Zero additional provider launches across all registry reads and routing calls!
        #expect(f.launches(".codex") == launchesBeforeRegistry)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await client.history().isEmpty)
        await service.stop()
    }

    /// Live worker dialogue: Lead quote + peer confirmation (`dialogue-peer`), peer veto (`dialogue-veto`),
    /// and human answer bound to exact live IDs (`dialogue-human`) without affecting P8 planning questions.
    @Test func workerDialogueLeadEvidencePeerVetoAndHumanAnswerBinding() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()

        // 1. Lead quote confirmed by peer (`dialogue-peer`): resolves without human escalation.
        let peerJob = try CoreIPC.Job(
            key: "wd-peer", project: f.project, goal: "dialogue-peer Use one unit",
            team: f.team, mode: .coordinate(test: "test.js"),
            interactive: true, interactiveQuestions: false, workerQuestions: true
        )
        let peerRun = try await client.start(peerJob)
        let peerGate = try await f.gate(client, peerRun.id, "plan")
        _ = try await client.approvePlan(peerRun.id, version: peerGate.version)
        _ = try await f.status(client, peerRun.id, "awaiting_human")
        let peerSnap = try await client.snapshot(peerRun.id)
        let peerHistory = try await client.workerDialogue(runID: peerRun.id, through: peerSnap.throughSeq)
        #expect(peerHistory.items.contains { $0.kind == "worker_peer_checked" && $0.confirmed == true })
        #expect(peerHistory.items.contains { $0.kind == "worker_lead_answer" })

        // 2. Peer veto (`dialogue-veto`): escalates to human with live `snapshot.worker_questions`.
        let vetoJob = try CoreIPC.Job(
            key: "wd-veto", project: f.project, goal: "dialogue-veto Use one unit",
            team: f.team, mode: .coordinate(test: "test.js"),
            interactive: true, interactiveQuestions: false, workerQuestions: true
        )
        let vetoRun = try await client.start(vetoJob)
        let vetoGate = try await f.gate(client, vetoRun.id, "plan")
        _ = try await client.approvePlan(vetoRun.id, version: vetoGate.version)

        let deadline = ContinuousClock.now + .seconds(15)
        var vetoSnap = try await client.snapshot(vetoRun.id)
        while (vetoSnap.workerQuestions ?? []).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            vetoSnap = try await client.snapshot(vetoRun.id)
        }
        let escalated = try #require(vetoSnap.workerQuestions?.first)
        let vetoHistory = try await client.workerDialogue(runID: vetoRun.id, taskID: escalated.taskId,
                                                          through: vetoSnap.throughSeq)
        #expect(vetoHistory.items.contains { $0.kind == "worker_peer_checked" && $0.confirmed == false })
        #expect(vetoHistory.items.contains { $0.kind == "worker_escalated" })

        // Stale request_id rejected; exact live IDs accepted and replay idempotently.
        await #expect(throws: Error.self) {
            _ = try await client.workerAnswer(
                runID: vetoRun.id, taskID: escalated.taskId, turnID: escalated.turnId,
                requestID: "expired-id", key: "bad-req",
                answers: [CoreIPC.QuestionAnswer(id: escalated.questions[0].id, text: "Use one unit")]
            )
        }
        let receipt = try await client.workerAnswer(
            runID: vetoRun.id, taskID: escalated.taskId, turnID: escalated.turnId,
            requestID: escalated.requestId, key: "veto-answer-1",
            answers: [CoreIPC.QuestionAnswer(id: escalated.questions[0].id, text: "Use one unit")]
        )
        #expect(receipt.accepted && !receipt.replayed)
        let replayed = try await client.workerAnswer(
            runID: vetoRun.id, taskID: escalated.taskId, turnID: escalated.turnId,
            requestID: escalated.requestId, key: "veto-answer-1",
            answers: [CoreIPC.QuestionAnswer(id: escalated.questions[0].id, text: "Use one unit")]
        )
        #expect(replayed.accepted && replayed.replayed)
        _ = try await f.status(client, vetoRun.id, "awaiting_human")
        await f.stop()
    }
}
