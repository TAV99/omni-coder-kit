import CryptoKit
import Foundation
import Testing
@testable import OmniCore

/// P12 against a disposable Core. The Lead is the offline CLI double and the adapter is Core's own
/// offline fixture, registered in a private tools.json. Swift only reads and decides; Core runs it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustToolTests {
    typealias Fixture = RustSteeringTests.Fixture
    typealias Latest = RustSteeringTests.Latest

    /// The Lead may read docs, so the adapter's single input lies in its frozen snapshot.
    func team() -> [CoreIPC.Agent] {
        var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex, permission: .read)
        lead.scope = "docs"
        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .claude, permission: .edit)
        frontend.scope = "b.js"
        return [lead, backend, frontend, CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
    }

    /// Project files and a passive MCP declaration Core must never run. Returns the adapter's pin.
    func prepare(_ f: Fixture) throws -> (adapter: URL, pin: String) {
        let fm = FileManager.default
        try fm.createDirectory(at: f.project.appendingPathComponent("docs"), withIntermediateDirectories: false)
        try Data("Checkout guide".utf8).write(to: f.project.appendingPathComponent("docs/checkout.md"))
        try Data(#"{"mcpServers":{"project-only":{"command":"NEVER_RUN"}}}"#.utf8)
            .write(to: f.project.appendingPathComponent(".mcp.json"))
        let adapter = f.tmp.appendingPathComponent("adapter")
        let cc = Process()
        cc.executableURL = URL(filePath: "/usr/bin/cc")
        cc.arguments = [f.root.appendingPathComponent("tests/fixtures/tool.c").path, "-o", adapter.path]
        try cc.run()
        while cc.isRunning { usleep(10_000) }
        guard cc.terminationStatus == 0 else { throw IPCError.invalidRequest }
        let pin = SHA256.hash(data: try Data(contentsOf: adapter)).map { String(format: "%02x", $0) }.joined()
        return (adapter, pin)
    }

    /// The owner registry, written by the test as the person would. Never by the app.
    func register(_ f: Fixture, adapter: URL, pin: String, transport: String) throws {
        let registry: [String: Any] = ["adapters": [[
            "adapter": "docs-local", "operation": "search", "transport": transport, "executable": adapter.path,
            "sha256": pin, "access": "read_only", "arguments": ["query"], "inputs": ["docs/checkout.md"], "result": "text",
        ]]]
        let url = f.home.appendingPathComponent("tools.json")
        try JSONSerialization.data(withJSONObject: registry).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func open(_ client: RustCoreClient, _ f: Fixture, runID: Int64? = nil) async throws -> (RustSession, Latest, Task<Void, Never>) {
        if runID == nil { try await client.saveTeam("Team", team: team()) }
        let s = try RustSession(client: client, project: f.project, preset: "Team", team: team(),
                                mode: .coordinate(test: "test.js"), runID: runID)
        let latest = Latest()
        let reader = Task { for await e in s.events { if case .desktop(let st, _) = e.payload { await latest.set(st) } } }
        return (s, latest, reader)
    }

    func draft(_ goal: String) -> RunDraft {
        RunDraft(goal: goal, preset: "Team", team: team(), mode: .coordinate, test: "test.js", localTools: true)
    }

    func until(_ s: RustSession, _ latest: Latest, seconds: Int = 25, _ ok: (DesktopState) -> Bool) async throws -> DesktopState {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try? await s.refresh()
            if let state = await latest.state, ok(state) { return state }
            try await Task.sleep(for: .milliseconds(40))
        }
        let last = await latest.state
        Issue.record("Timed out: status \(last?.status ?? "none"), gate \(last?.gate?.kind ?? "none"), tools \(String(describing: last?.tools?.requests))")
        throw IPCError.invalidResponse
    }

    func words(_ client: RustCoreClient, _ id: Int64) async throws -> String {
        let timeline = try await client.timeline(id, after: 0, through: try await client.snapshot(id).throughSeq)
        return timeline.items.map(\.text).joined(separator: "\n")
    }

    @Test func allowOnceRunsOnceAndThePlanCitesTheResult() async throws {
        let f = try Fixture()
        let (adapter, pin) = try prepare(f)
        let client = try await f.start()
        #expect(client.supportsLocalTools)
        try register(f, adapter: adapter, pin: pin, transport: "mcp_stdio")
        let (s, latest, reader) = try await open(client, f)
        defer { reader.cancel() }
        // Rehearsal never runs adapters, so the option is refused before sending.
        var rehearsal = draft("p12-lookup")
        rehearsal.mode = .rehearse
        #expect(!rehearsal.problems.isEmpty)
        let runID = try await s.createRun(draft("p12-lookup"))
        let id = try #require(Int64(runID))
        let gated = try await until(s, latest) { $0.gate?.isTool == true && $0.toolPreview != nil }
        let gate = try #require(gated.gate)
        #expect(gate.requestId == "t1" && gate.version == 1 && gate.adapter == "docs-local" && gate.operation == "search")
        let tools = try #require(gated.tools)
        #expect(tools.enabled && tools.registry == "ok" && tools.requests.map(\.state) == ["pending"])
        #expect(tools.adapters.first?.state == "trusted" && tools.adapters.first?.eligible == true)
        #expect(tools.adapters.first?.sha256 == pin && tools.adapters.first?.arguments == ["query"])
        #expect(tools.discovered?.mcpNames == ["project-only"])
        let preview = try #require(gated.toolPreview)
        #expect(preview.arguments == ["query": "checkout"] && preview.inputs == ["docs/checkout.md"])
        #expect(preview.access == "read_only" && preview.timeoutMs == 10_000 && preview.sha256 == pin)
        #expect(preview.transport == "mcp_stdio" && preview.inputDigest.count == 64 && preview.requestDigest.count == 64)
        #expect(gated.toolSeqs["t1"] != nil)
        // A stale version is refused locally; chat cannot grant anything.
        await #expect(throws: CoreError.self) {
            try await s.decideTool(runID: runID, requestID: "t1", version: 2, decision: .allowOnce)
        }
        // A second window reviewing the same gate.
        let (other, otherLatest, otherReader) = try await open(try await RustCoreClient.connect(home: f.home), f, runID: id)
        defer { otherReader.cancel() }
        _ = try await until(other, otherLatest) { $0.toolPreview?.requestId == "t1" }
        let receipt = try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        #expect(receipt.accepted && !receipt.replayed && receipt.decision == "allow_once")
        // The other window's competing decision is refused by Core and is never resubmitted.
        await #expect(throws: (any Error).self) {
            try await other.decideTool(runID: runID, requestID: "t1", version: 1, decision: .deny)
        }
        #expect(await otherLatest.state?.pendingTool == nil)
        let planned = try await until(s, latest) { $0.gate?.kind == "plan" }
        let request = try #require(planned.tools?.requests.first)
        #expect(request.state == "succeeded" && request.resultDigest?.count == 64)
        #expect(planned.plan?.toolResults.map(\.resultDigest) == [request.resultDigest!])
        #expect(planned.plan?.toolResults.first?.requestId == "t1" && planned.toolPreview == nil && planned.pendingTool == nil)
        // A direct decision with a new key cannot reopen the closed gate.
        await #expect(throws: (any Error).self) {
            try await client.decideTool(id, requestId: "t1", version: 1, key: "late", decision: .allowOnce)
        }
        let text = try await words(client, id)
        #expect(text.contains("Lead xin tra cứu bằng docs-local · search (t1)") && text.contains("Bạn cho phép t1 chạy một lần"))
        #expect(text.components(separatedBy: "Core chạy công cụ cho t1").count == 2)
        for secret in ["checkout", "Checkout guide", "fixture excerpt", "NEVER_RUN", "docs/"] { #expect(!text.contains(secret)) }
        try await s.controlRun(runID: runID, action: .cancel)
        await f.stop()
    }

    @Test func denialChangedInputsPauseTimeoutCancelAndCrash() async throws {
        let f = try Fixture()
        let (adapter, pin) = try prepare(f)
        var client = try await f.start()
        try register(f, adapter: adapter, pin: pin, transport: "plugin_json")
        var (s, latest, reader) = try await open(client, f)

        // Denial returns control to the Lead without launching a process.
        var runID = try await s.createRun(draft("p12-lookup"))
        _ = try await until(s, latest) { $0.toolPreview != nil }
        try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .deny)
        var state = try await until(s, latest) { $0.gate?.kind == "plan" }
        #expect(state.tools?.requests.first?.state == "denied" && state.plan?.toolResults.isEmpty == true)
        #expect(!(try await words(client, Int64(runID)!)).contains("Core chạy"))
        try await s.controlRun(runID: runID, action: .cancel)
        _ = try await until(s, latest) { $0.status == "cancelled" }

        // Changed inputs expire the preview: Core refuses, the app reads again and sends nothing new.
        runID = try await s.createRun(draft("p12-lookup"))
        _ = try await until(s, latest) { $0.toolPreview != nil }
        try Data("Checkout guide v2".utf8).write(to: f.project.appendingPathComponent("docs/checkout.md"))
        await #expect(throws: IPCError.self) {
            try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        }
        state = try await until(s, latest) { $0.tools?.requests.first?.state == "expired" }
        #expect(state.pendingTool == nil && state.tools?.requests.count == 1)
        #expect(!(try await words(client, Int64(runID)!)).contains("Core chạy"))
        try Data("Checkout guide".utf8).write(to: f.project.appendingPathComponent("docs/checkout.md"))
        try await s.controlRun(runID: runID, action: .cancel)
        _ = try await until(s, latest) { $0.status == "cancelled" }

        // Paused runs take no decision; a timeout fails without a usable result.
        runID = try await s.createRun(draft("p12-hang"))
        _ = try await until(s, latest) { $0.toolPreview != nil }
        try await s.controlRun(runID: runID, action: .pause)
        _ = try await until(s, latest) { $0.status == "paused" }
        await #expect(throws: CoreError.self) {
            try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        }
        try await s.controlRun(runID: runID, action: .resume)
        _ = try await until(s, latest) { $0.status == "running" && $0.toolPreview != nil }
        try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        state = try await until(s, latest, seconds: 30) { $0.tools?.requests.first?.state == "failed" }
        #expect(state.tools?.requests.first?.resultDigest == nil)
        try await s.controlRun(runID: runID, action: .cancel)
        _ = try await until(s, latest) { $0.status == "cancelled" }

        // Cancelling a running lookup settles it as cancelled.
        runID = try await s.createRun(draft("p12-hang"))
        _ = try await until(s, latest) { $0.toolPreview != nil }
        try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        _ = try await until(s, latest) { $0.tools?.requests.first?.state == "running" }
        try await s.controlRun(runID: runID, action: .cancel)
        state = try await until(s, latest) { $0.status == "cancelled" }
        #expect(state.tools?.requests.first?.state == "cancelled")

        // A crash during a lookup leaves it unknown. Restart never runs it again.
        runID = try await s.createRun(draft("p12-hang"))
        let crashed = try #require(Int64(runID))
        _ = try await until(s, latest) { $0.toolPreview != nil }
        try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        _ = try await until(s, latest) { $0.tools?.requests.first?.state == "running" }
        reader.cancel()
        await f.stop()
        client = try await f.start()
        (s, latest, reader) = try await open(client, f, runID: crashed)
        defer { reader.cancel() }
        state = try await until(s, latest) { $0.tools?.requests.first?.state == "unknown" }
        #expect(state.gate == nil && state.toolPreview == nil && state.status == "interrupted")
        #expect(try await client.recoveryStatus(crashed).state == "retry_required")
        await #expect(throws: CoreError.self) {
            try await s.decideTool(runID: runID, requestID: "t1", version: 1, decision: .allowOnce)
        }
        #expect((try await words(client, crashed)).components(separatedBy: "Core chạy công cụ cho t1").count == 2)
        await f.stop()
    }
}
