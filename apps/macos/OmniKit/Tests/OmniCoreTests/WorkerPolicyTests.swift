import Foundation
import Testing
@testable import OmniCore

/// The I2 worker contract fixtures (native/WORKER-IPC.md). A contract run reads them from
/// OMNI_CONTRACT_NATIVE; a plain `swift test` reads the repository copy. A missing file fails.
enum WorkerFixtures {
    struct Missing: Error {}

    static var directory: URL {
        if let root = ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] {
            return URL(filePath: root).appendingPathComponent("examples/coordinate")
        }
        var url = URL(filePath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("native/examples/coordinate")
    }

    static func data(_ name: String) throws -> Data {
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else {
            Issue.record("Missing worker fixture \(name): \(url.path)")
            throw Missing()
        }
        return data
    }

    static func object(_ name: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data(name)) as? [String: Any])
    }

    static let policies = ["execution-policy.json", "isolated.json", "worker-tools.json", "worker-artifacts.json"]

    /// Core's stored form: serde fills these defaults and drops the snapshot workspace.
    static func normalized(_ name: String) throws -> [String: Any] {
        var policy: [String: Any] = ["order": "critical_path", "max_parallel": 4, "provider_limits": [String: Int](),
                                     "worker_context": "full"]
        policy.merge(try object(name)) { $1 }
        return policy
    }

    /// Wraps a result in the JSON-RPC frame that the app's socket reader decodes.
    static func decode<T: Decodable>(_ type: T.Type, _ result: Any) throws -> T {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": "fixture", "result": result])
        return try RPC.decode(body + Data([10]), id: "fixture")
    }

    static func encoded(_ value: some Encodable) throws -> Any {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try JSONSerialization.jsonObject(with: encoder.encode(value))
    }

    static func same(_ a: Any, _ b: Any) -> Bool {
        (a as? NSObject)?.isEqual(b) == true
    }
}

@Suite struct WorkerPolicyDecodingTests {
    @Test func rpcPreservesDynamicKeysWithUnderscores() throws {
        let names = ["future_cli", "futureCli"]
        let versions = [names[0]: "v1", names[1]: "v2"]
        let limits = [names[0]: 1, names[1]: 2]
        let policy = try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, [
            "provider_limits": limits,
            "worker_tools": ["versions": versions, "max_calls": 4, "timeout_seconds": 10] as [String: Any]
        ] as [String: Any])
        #expect(policy.providerLimits == limits)
        #expect(policy.workerTools?.versions == versions)
        let roundTrip = try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, WorkerFixtures.encoded(policy))
        #expect(roundTrip.providerLimits == limits)
        #expect(roundTrip.workerTools?.versions == versions)

        let paths = ["api_route.js", "apiRoute.js"]
        let files = Dictionary(uniqueKeysWithValues: paths.map {
            ($0, ["path": $0, "first": "a", "second": "b", "status": "pending"])
        })
        let graph = try WorkerFixtures.decode(CoreIPC.Graph.self, [
            "id": 1, "attempt": 1, "status": "running", "tasks": [], "shared_files": files
        ] as [String: Any])
        #expect(graph.sharedFiles.mapValues(\.path) == Dictionary(uniqueKeysWithValues: paths.map { ($0, $0) }))
    }

    @Test func recordedSnapshotDecodesThroughTheRPCReader() throws {
        let fixture = try WorkerFixtures.object("worker-snapshot.json")
        let snapshot = try WorkerFixtures.decode(CoreIPC.Snapshot.self, fixture)
        let run = try WorkerFixtures.decode(CoreIPC.Run.self, try #require(fixture["run"]))
        let policy = try #require(run.executionPolicy)
        #expect(policy.workspace == .isolated)
        #expect(policy.workerArtifacts == true)
        #expect(policy.workerTools?.versions == ["codex": "offline 1.0", "claude": "offline 1.0", "agy": "offline 1.0"])
        #expect(snapshot.run.executionPolicy == policy)
        #expect(snapshot.gate?.executionPolicy == policy)
        #expect(snapshot.graph?.executionPolicy == policy)
        #expect(policy.isRepresentable)
    }

    /// Four policies, each as a standalone run and inside a snapshot (run, gate and graph),
    /// plus the team assembly and usage report that carry the same object.
    @Test(arguments: WorkerFixtures.policies)
    func everyPolicyDecodesInEveryCarrier(_ name: String) throws {
        let wire = try WorkerFixtures.normalized(name)
        var fixture = try WorkerFixtures.object("worker-snapshot.json")
        for key in ["run", "gate", "graph"] {
            var member = try #require(fixture[key] as? [String: Any])
            member["execution_policy"] = wire
            if key == "gate" {
                // Task IDs with underscores are values, never rewritten keys.
                var tasks = try #require(member["tasks"] as? [[String: Any]])
                tasks[0]["id"] = "api_route"
                member["tasks"] = tasks
                member["waves"] = [["wave": 1, "tasks": ["api_route", "b"]]]
            }
            fixture[key] = member
        }
        let run = try WorkerFixtures.decode(CoreIPC.Run.self, try #require(fixture["run"]))
        let snapshot = try WorkerFixtures.decode(CoreIPC.Snapshot.self, fixture)
        let policy = try #require(run.executionPolicy)
        #expect(snapshot.run.executionPolicy == policy)
        #expect(snapshot.gate?.executionPolicy == policy)
        #expect(snapshot.graph?.executionPolicy == policy)
        #expect(snapshot.gate?.tasks?.first?.id == "api_route")
        #expect(snapshot.gate?.waves?.first?.tasks == ["api_route", "b"])
        #expect(policy.isRepresentable)
        #expect(policy.isValid)
        #expect(WorkerFixtures.same(try WorkerFixtures.encoded(policy), wire), "\(name) re-encodes in snake_case")

        let assembly: [String: Any] = ["preset": "Team", "preset_digest": "d", "test": "test.js", "team": [], "reason": "r",
                                       "goal": "g", "digest": "x", "execution_policy": wire]
        #expect(try WorkerFixtures.decode(CoreIPC.DiscoveryAssembly.self, assembly).executionPolicy == policy)

        let totals: [String: Any] = ["calls": 0, "errors": 0, "blocked": 0, "input_bytes": 0, "serialized_bytes": 0,
                                     "output_bytes": 0, "estimated_input_tokens": 0, "estimated_output_tokens": 0,
                                     "removed_context_bytes": 0]
        let report: [String: Any] = ["id": 4, "enabled": true, "execution_policy": wire, "estimator": "bytes/4",
                                     "totals": totals, "by_role": [:], "by_provider": ["claude": totals],
                                     "by_task": ["api_route": totals], "reused_tasks": 0, "attempts": []]
        let decoded = try WorkerFixtures.decode(CoreIPC.ExecutionReport.self, report)
        #expect(decoded.executionPolicy == policy)
        #expect(decoded.byProvider.keys.sorted() == ["claude"])
    }
}

/// Health negotiation, pins and the checks that gate every new submission (WORKER-IPC.md).
@Suite struct WorkerSupportTests {
    static let methods = #""v1.execution_report","v1.task_workspaces","v1.task_diff","v1.probe""#

    static func health(_ capabilities: String?, methods: String = methods) throws -> CoreIPC.Health {
        let extra = capabilities.map { #","worker_capabilities":"# + $0 } ?? ""
        let json = #"{"protocol":1,"pid":7,"running":0,"version":"0.1.0","methods":[\#(methods)]\#(extra)}"#
        return try WorkerFixtures.decode(CoreIPC.Health.self, try JSONSerialization.jsonObject(with: Data(json.utf8)))
    }

    static func published() throws -> String {
        String(decoding: try WorkerFixtures.data("worker-capabilities.json"), as: UTF8.self)
    }

    @Test func isolatedDefaultRequiresTheNewFeatureAndEvidenceMethods() throws {
        let modern = try Self.published()
        let legacy = modern.replacingOccurrences(of: #", "isolated_default""#, with: "")
        let supported = WorkerSupport(health: try Self.health(modern))
        let old = WorkerSupport(health: try Self.health(legacy))
        let partial = WorkerSupport(health: try Self.health(modern, methods: #""v1.execution_report","v1.task_workspaces","v1.probe""#))
        #expect(supported.isolatedDefault)
        #expect(!old.isolatedDefault && old.workerArtifacts)
        #expect(!partial.isolatedDefault)
    }

    static func agent(_ name: String, _ role: CoreIPC.Role, _ provider: Runtime, _ permission: CoreIPC.Permission = .prompt,
                      fallback: [String]? = nil) -> CoreIPC.Agent {
        var agent = CoreIPC.Agent(name: name, role: role, provider: provider, permission: permission)
        agent.fallbackWorkers = fallback
        return agent
    }

    /// Two editors (Claude, AGY with Claude as replacement) and a read-only Codex worker.
    static let team = [agent("Lead", .lead, .codex), agent("Backend", .worker, .claude, .edit),
                       agent("Frontend", .worker, .agy, .edit, fallback: ["Backend"]), agent("Docs", .worker, .codex, .read),
                       agent("Review", .reviewer, .codex)]

    static func policy(_ name: String) throws -> CoreIPC.ExecutionPolicy {
        try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, try WorkerFixtures.object(name))
    }

    @Test func publishedCapabilitiesEnableEveryExtension() throws {
        let health = try Self.health(try Self.published())
        let support = WorkerSupport(health: health)
        #expect(health.workerCapabilities?.version == 1)
        #expect(support.isolated && support.workerTools && support.workerArtifacts && support.contextCompaction)
        #expect(support.pinProviders == [.codex, .claude, .agy])
        #expect(support.callsRange == 2...8 && support.timeoutRange == 1...180 && support.versionBytes == 64)
        #expect(support.workerBytesRange == 1024...262_144)
        #expect(support.note == nil)
        for name in WorkerFixtures.policies {
            #expect(support.issues(try Self.policy(name), team: Self.team).isEmpty, "\(name)")
        }
    }

    @Test func missingPartialOrInvalidCapabilitiesKeepOldPathsOnly() throws {
        let legacy = try Self.policy("execution-policy.json")
        var worktree = legacy
        worktree.workspace = .gitWorktree
        let isolated = try Self.policy("isolated.json")
        let unknownVersion = try Self.published().replacingOccurrences(of: #""version": 1"#, with: #""version": 2"#)
        let partial = try Self.published().replacingOccurrences(of: #""worker_tools", "#, with: "")
        let badLimits = try Self.published().replacingOccurrences(of: #""max_calls": 8"#, with: #""max_calls": 1"#)
        let odd = #"{"version":1,"features":["isolated_workspace","w9_future"],"providers":["codex","future_cli"],"limits":{}}"#
        let cases: [(String?, Bool, Bool, Bool)] = [  // capabilities, isolated, tools, rejected
            (nil, false, false, false), (unknownVersion, false, false, true), (#"{"version":"1"}"#, false, false, true),
            (#"[]"#, false, false, true), (partial, true, false, false), (badLimits, true, false, false), (odd, true, false, false),
        ]
        for (capabilities, isolatedOK, toolsOK, rejected) in cases {
            let support = WorkerSupport(health: try Self.health(capabilities))
            #expect(support.isolated == isolatedOK, "\(capabilities ?? "nil")")
            #expect(support.workerTools == toolsOK)
            #expect(support.capabilitiesRejected == rejected)
            #expect(support.issues(legacy, team: Self.team).isEmpty)
            #expect(support.issues(worktree, team: Self.team).isEmpty)
            #expect(support.issues(isolated).isEmpty == isolatedOK)
            #expect(!support.issues(try Self.policy("worker-tools.json"), team: Self.team).isEmpty)
            #expect(support.note != nil)
        }
        // Methods still decide: a capability object cannot stand in for a missing worktree read.
        let noDiff = try Self.health(try Self.published(), methods: #""v1.execution_report","v1.task_workspaces","v1.probe""#)
        #expect(!WorkerSupport(health: noDiff).isolated)
        let noProbe = try Self.health(try Self.published(), methods: #""v1.execution_report","v1.task_workspaces","v1.task_diff""#)
        #expect(WorkerSupport(health: noProbe).isolated && !WorkerSupport(health: noProbe).workerTools)
        #expect(WorkerSupport.none.issues(legacy).count == 1)
    }

    @Test func toolChecksCoverEditorsReplacementsAndAdvertisedBounds() throws {
        let support = WorkerSupport(health: try Self.health(try Self.published()))
        var policy = try Self.policy("worker-tools.json")
        policy.workerTools?.versions = ["claude": "offline 1.0"]
        #expect(support.issues(policy, team: Self.team).contains { $0.contains("Antigravity CLI") })
        #expect(support.issues(policy).isEmpty, "Core picks the team for routing; coverage is checked on the assembly")
        #expect(WorkerSupport.editorProviders(Self.team) == [.claude, .agy])
        var reviewers = Self.team
        reviewers[3].permission = .edit
        #expect(WorkerSupport.editorProviders(reviewers) == [.codex, .claude, .agy])

        policy = try Self.policy("worker-tools.json")
        for (calls, timeout) in [(1, 10), (9, 10), (4, 0), (4, 181)] {
            policy.workerTools?.maxCalls = calls
            policy.workerTools?.timeoutSeconds = timeout
            #expect(!support.issues(policy, team: Self.team).isEmpty, "\(calls) \(timeout)")
        }
        policy = try Self.policy("worker-tools.json")
        policy.workerContext = .full
        #expect(support.issues(policy).contains { $0.contains("Chỉ tệp của tác vụ") })
        policy = try Self.policy("worker-tools.json")
        policy.workspace = .gitWorktree
        #expect(!support.issues(policy).isEmpty)
        var artifacts = try Self.policy("isolated.json")
        artifacts.workerArtifacts = true
        #expect(support.issues(artifacts).contains { $0.contains("cần bật công cụ worker") })
        policy = try Self.policy("worker-tools.json")
        policy.maxWorkerBytes = 1023
        #expect(!support.issues(policy).isEmpty)
    }

    @Test func pinsKeepExactBytesAndRejectLongOrControlText() throws {
        let nfc = "phiên bản 1.0", nfd = "phie\u{302}n ba\u{309}n 1.0"
        #expect(nfc == nfd, "Swift treats these as equal strings")
        let a = CoreIPC.WorkerTools(versions: ["codex": nfc]), b = CoreIPC.WorkerTools(versions: ["codex": nfd])
        #expect(a != b, "pins compare by UTF-8 bytes")
        #expect(CoreIPC.WorkerTools.validPin(String(repeating: "ệ", count: 21)))       // 63 bytes
        #expect(!CoreIPC.WorkerTools.validPin(String(repeating: "ệ", count: 22)))      // 66 bytes
        #expect(CoreIPC.WorkerTools.validPin(String(repeating: "x", count: 64)))
        #expect(!CoreIPC.WorkerTools.validPin(String(repeating: "x", count: 65)))
        for bad in ["", " 1.0", "1.0 ", "1.0\nbuild 7", "1.0\u{7}"] { #expect(!CoreIPC.WorkerTools.validPin(bad), "\(bad)") }
        #expect(CoreIPC.WorkerTools.validPin("codex-cli 0.9  (beta)"), "interior spaces are part of the pin")

        let support = WorkerSupport(health: try Self.health(try Self.published()))
        var policy = try Self.policy("worker-tools.json")
        policy.workerTools?.versions["codex"] = String(repeating: "x", count: 65)
        #expect(support.issues(policy).contains { $0.contains("codex") && $0.contains("64 byte") })
    }

    @Test func isolatedClaudeRegressionIsScopedToEditorPins() throws {
        let support = WorkerSupport(health: try Self.health(try Self.published()))
        let bad = "2.1.347 (Claude Code)"
        var policy = try Self.policy("worker-tools.json")
        for (cli, version, blocked) in [("claude", bad, true), ("claude", "2.1.347", true),
                                        ("claude", "2.1.353 (Claude Code)", false),
                                        ("claude", "2.1.3470", false), ("agy", "2.1.347", false)] {
            let probe = [["provider": cli, "version": version, "available": true,
                          "detail": "ok", "worker_pin_eligible": true] as [String: Any]]
            let rows = try WorkerFixtures.decode([RustCoreClient.ProbeRow].self, probe).compactMap(\.provider)
            let check = WorkerPinCheck(pid: 7, providers: rows, support: support)
            #expect(check.rows.first?.available == true)
            #expect(check.pins[cli] == (blocked ? nil : version))
            policy = try Self.policy("worker-tools.json")
            policy.workerTools?.versions[cli] = version
            #expect(support.issues(policy, team: Self.team).isEmpty == !blocked)
            #expect(support.issues(policy).isEmpty == !blocked)
            #expect(policy.workerTools?.versions[cli] == version)
        }
        policy.workerTools?.versions["claude"] = bad
        #expect(support.issues(policy, team: [Self.agent("Review", .reviewer, .claude)]).isEmpty)
        let fallback = [Self.agent("Main", .worker, .agy, .edit, fallback: ["Backup"]),
                        Self.agent("Backup", .worker, .claude, .read)]
        #expect(support.issues(policy, team: fallback).contains { $0.contains("2.1.353") })
    }

    @Test func probeRowsBecomePinsOnlyWhenEligible() throws {
        let rows: [[String: Any]] = [
            ["provider": "codex", "version": "offline 1.0", "available": true, "detail": "ok", "worker_pin_eligible": true],
            ["provider": "claude", "version": "2.1 (shortened)", "available": true, "detail": "ok"],
            ["provider": "agy", "version": "phie\u{302}n 1", "available": true, "detail": "ok", "worker_pin_eligible": true],
            ["provider": "future", "version": "9", "available": true, "detail": "ok", "worker_pin_eligible": true],
        ]
        let decoded = try WorkerFixtures.decode([RustCoreClient.ProbeRow].self, rows).compactMap(\.provider)
        #expect(decoded.map(\.provider) == [.codex, .claude, .agy], "an unknown CLI row is skipped, not fatal")
        let support = WorkerSupport(health: try Self.health(try Self.published()))
        let check = WorkerPinCheck(pid: 7, providers: decoded, support: support)
        #expect(check.pins["codex"] == "offline 1.0")
        #expect(check.pins["claude"] == nil, "missing eligibility is false")
        #expect(check.pins["agy"].map { Array($0.utf8) } == Array("phie\u{302}n 1".utf8))
        #expect(!check.confirms("agy", "phiên 1"), "a precomposed spelling is a different pin")
        #expect(check.isCurrent(for: try Self.health(nil)))
        let other = try WorkerFixtures.decode(CoreIPC.Health.self, ["protocol": 1, "pid": 8, "running": 0, "version": "0.1.0"])
        #expect(!check.isCurrent(for: other), "a check belongs to the connection that ran it")
        let unavailable = WorkerPinCheck(pid: 7, providers: decoded, support: WorkerSupport(health: try Self.health(nil)))
        #expect(unavailable.pins.isEmpty, "no advertised provider list, no pins")
    }
}

/// Stored policies stay readable and are never silently changed or resent.
@Suite struct WorkerPolicyCompatibilityTests {
    private func run(policy: [String: Any]) throws -> CoreIPC.Run {
        var run = try #require(try WorkerFixtures.object("worker-snapshot.json")["run"] as? [String: Any])
        run["execution_policy"] = policy
        run["project"] = "/tmp"  // Job resolves the project path.
        return try WorkerFixtures.decode(CoreIPC.Run.self, run)
    }

    @Test func unknownValuesStayReadableAndBlockReplay() throws {
        var future = try WorkerFixtures.normalized("isolated.json")
        future["workspace"] = "remote_vm"
        future["order"] = "fastest_first"
        future["w9_budget"] = ["max": 3]
        let run = try run(policy: future)
        let policy = try #require(run.executionPolicy)
        #expect(policy.workspace == .unknown("remote_vm"))
        #expect(policy.workspace != .snapshot, "never read as snapshot")
        #expect(policy.order == nil && policy.unrecognized == ["order=fastest_first", "w9Budget"])
        #expect(!policy.isRepresentable && !policy.isValid)
        #expect(policy.usesWorktrees)
        #expect(policy.unrepresentable.contains { $0.contains("remote_vm") })
        let support = WorkerSupport(health: try WorkerSupportTests.health(try WorkerSupportTests.published()))
        #expect(support.issues(policy).first?.contains("không hiểu") == true)
        #expect(throws: IPCError.self) {
            try RustSession.retryJob(for: run, key: "k", shareHandoff: false, questions: false, support: support)
        }
        #expect(throws: IPCError.self) { try RustSession.requireReviewable(policy) }
        #expect(throws: IPCError.invalidRequest) {
            try CoreIPC.Job(key: "k", project: URL(filePath: "/tmp"), goal: "g", team: run.team, mode: .coordinate(test: "t"),
                            interactive: true, executionPolicy: policy)
        }
        var tools = try WorkerFixtures.normalized("worker-tools.json")
        tools["worker_tools"] = ["versions": ["codex": "1"], "max_calls": 4, "timeout_seconds": 10, "sandbox": true]
        #expect(try self.run(policy: tools).executionPolicy?.isRepresentable == false)
    }

    @Test func retryResendsTheReviewedPolicyOnlyWhenTheConnectionAcceptsIt() throws {
        let run = try run(policy: try WorkerFixtures.normalized("worker-artifacts.json"))
        let full = WorkerSupport(health: try WorkerSupportTests.health(try WorkerSupportTests.published()))
        let job = try RustSession.retryJob(for: run, key: "child", shareHandoff: false, questions: false, support: full)
        #expect(job.executionPolicy == run.executionPolicy?.submitted)
        #expect(job.parent == run.id)
        // An older connection reads the run but cannot take the policy again.
        let old = WorkerSupport(health: try WorkerSupportTests.health(nil))
        #expect(throws: IPCError.self) {
            try RustSession.retryJob(for: run, key: "child", shareHandoff: false, questions: false, support: old)
        }
        #expect(throws: IPCError.self) {
            try RustSession.retryJob(for: run, key: "child", shareHandoff: false, questions: false, policy: true, worktrees: true)
        }
        #expect(try RustSession.requireReviewable(run.executionPolicy) == ())
    }

    @Test func submissionsSendOnlyTheReviewedFieldsInSnakeCase() throws {
        for name in WorkerFixtures.policies {
            let example = try WorkerFixtures.object(name)
            let policy = try WorkerSupportTests.policy(name)
            let job = try CoreIPC.Job(key: "k", project: URL(filePath: "/tmp"), goal: "g", team: WorkerSupportTests.team,
                                      mode: .coordinate(test: "t"), interactive: true, executionPolicy: policy)
            let sent = try #require((try WorkerFixtures.encoded(job) as? [String: Any])?["execution_policy"])
            #expect(WorkerFixtures.same(sent, example), "\(name)")
            #expect(policy.matchesReview(try WorkerFixtures.decode(CoreIPC.ExecutionPolicy.self, try WorkerFixtures.normalized(name))))
        }
        var off = try WorkerSupportTests.policy("worker-tools.json")
        off.workerArtifacts = false
        let sent = try #require(try WorkerFixtures.encoded(off.submitted) as? [String: Any])
        #expect(sent["worker_artifacts"] == nil && sent["unrecognized"] == nil)
        var changed = try WorkerSupportTests.policy("worker-tools.json")
        changed.workerTools?.versions["codex"] = "offline 1.1"
        #expect(!changed.matchesReview(try WorkerSupportTests.policy("worker-tools.json")), "a changed pin needs a new review")
    }
}

/// W6/W7 evidence samples and the Vietnamese refusal texts.
@Suite struct WorkerEvidenceTests {
    @Test func samplesDecodeWithoutReadingBodies() throws {
        let sample = try WorkerFixtures.object("worker-evidence.json")
        let attempt = try WorkerFixtures.decode(CoreIPC.UsageAttempt.self, try #require(sample["compacted_attempt"]))
        let compaction = try #require(attempt.compaction)
        #expect(compaction.omittedOperations == [2] && compaction.omittedBytes == 3072)
        #expect(compaction.originalSerializedBytes == 10521)
        let totals = CoreIPC.UsageTotals.zero.adding(attempt)
        #expect(totals.removedContextBytes == 4230 && totals.serializedBytes == 6291, "removed bytes are not added twice")
        #expect(WorkerText.compaction(compaction).contains("1 thao tác"))

        let workspaces = try WorkerFixtures.decode(CoreIPC.TaskWorkspaces.self, try #require(sample["task_workspaces"]))
        #expect(workspaces.items.map(\.isolationDigest?.count) == [64, 64])
        #expect(workspaces.items.map { $0.files.count } == [1, 1])

        let events = try WorkerFixtures.decode([CoreIPC.Event].self, try #require(sample["events"]))
        #expect(events.map { $0.artifactReceipt?.bytes } == [220_262, 220_078])
        let run = try WorkerFixtures.decode(CoreIPC.Run.self, try #require(try WorkerFixtures.object("worker-snapshot.json")["run"]))
        var projection = Projection()
        _ = try projection.consume(events, run: run)
        #expect(projection.receipts.map(\.taskID) == ["a", nil])
        #expect(projection.receipts.map(\.kind) == ["task_completed", "proposal"])
        #expect(WorkerText.receipt(projection.receipts[0].receipt).contains("7452b99f7c8c"))

        let probe = try WorkerFixtures.decode([RustCoreClient.ProbeRow].self, try #require(sample["probe"])).compactMap(\.provider)
        let support = WorkerSupport(health: try WorkerSupportTests.health(try WorkerSupportTests.published()))
        #expect(WorkerPinCheck(pid: 7, providers: probe, support: support).pins.count == 3)
    }

    @Test func invalidReceiptsAreIgnored() throws {
        for message in [#"{"artifact":{"bytes":-1,"sha256":"\#(String(repeating: "a", count: 64))"}}"#,
                        #"{"artifact":{"bytes":1,"sha256":"short"}}"#, #"not json"#, #"{"summary":"done"}"#] {
            let event = try WorkerFixtures.decode(CoreIPC.Event.self, ["seq": 1, "at": 0, "phase": "cook", "agent": "A",
                                                                         "kind": "task_completed", "message": message])
            #expect(event.artifactReceipt == nil)
        }
    }

    @Test func refusalsExplainWhatTheyAreNot() {
        for code in ["worker_tools_unavailable", "worker_tool_denied", "worker_tool_limit", "worker_context_limit", "workspace_failed"] {
            let text = ExecutionText.failure(code)
            #expect(text?.contains("không phải lỗi hạn mức hay đăng nhập") == true, "\(code)")
            #expect(ExecutionText.reason(code) != nil)
            #expect(WorkerText.policyRefusals.contains(code))
        }
        #expect(ExecutionText.failure("quota") == nil)
        #expect(!WorkerText.policyRefusals.contains("auth_required") && !WorkerText.policyRefusals.contains("quota"))
    }
}

/// I4C screen check: Core's fixed English texts reached the person verbatim.
@Suite struct CoreTextTranslationTests {
    @Test func interruptedRunsAndInactiveCommandsReadInVietnamese() {
        let interrupted = ExecutionText.failure("service_interrupted")
        #expect(interrupted?.contains("Core đã dừng") == true)
        #expect(IPCError.remote(code: -32000, message: "Run is not active").localizedDescription.contains("không còn chạy"))
        #expect(IPCError.remote(code: -32000, message: "Some other reply").localizedDescription == "Some other reply")
    }
}
