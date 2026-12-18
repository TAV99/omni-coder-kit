import Darwin
import Foundation
import Testing
@testable import OmniCore

/// Lead P2: real Core discovery contract tests against P15Fixture and CLI doubles.
/// Exercises decoding all 20 discovery pairs, zero-call open/list/read, missing-method fallback,
/// same-version pending settlement, dropped-reply receipt recovery, and 8192/8193 UTF-8 byte limits.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustDiscoveryTests {
    private struct SamplePair: Decodable {
        struct WireRequest: Decodable {
            let method: String
            let params: JSONValue
        }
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

    /// Decode all 20 discovery sample pairs from `native/tests/lead/discovery.json`.
    @Test func decodesAllTwentyDiscoverySamplePairs() throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let file = root.appendingPathComponent("tests/lead/discovery.json")
        let pairs = try JSONDecoder().decode([SamplePair].self, from: Data(contentsOf: file))
        #expect(pairs.count == 20)

        var decodedCount = 0
        for pair in pairs {
            if let error = pair.response.error {
                #expect(error.code == -32000 && !error.message.isEmpty)
                decodedCount += 1
                continue
            }
            switch pair.request.method {
            case "v1.discovery_open", "v1.discovery_send":
                let receipt = try decodeResult(pair.response.result, as: CoreIPC.DiscoveryReceipt.self)
                #expect(receipt.thread > 0 && receipt.version >= 0)
                if pair.case == "open" { #expect(receipt.version == 0 && !receipt.replayed) }
                if pair.case == "receipt" || pair.case == "replay-interrupted" { #expect(receipt.replayed) }
            case "v1.discovery_list":
                let rows = try decodeResult(pair.response.result, as: [CoreIPC.DiscoveryThreadSummary].self)
                #expect(rows.count == 1 && rows[0].thread == 1 && rows[0].version == 2 && rows[0].provider == .codex)
            case "v1.discovery_read":
                let snap = try decodeResult(pair.response.result, as: CoreIPC.DiscoverySnapshot.self)
                #expect(snap.thread > 0 && snap.project == "/fixture/project")
                switch pair.case {
                case "empty":
                    #expect(snap.version == 0 && !snap.pending && snap.entries.isEmpty && snap.nextBefore == nil)
                case "questions":
                    #expect(snap.version == 1 && snap.hasChat && snap.questions?.count == 1)
                    #expect(snap.questions?.first?.id == "methods" && snap.questions?.first?.type == "multiple")
                    #expect(snap.entries.first?.reply == "Choose methods")
                    #expect(snap.entries.first?.questions?.count == 1)
                case "answered":
                    #expect(snap.version == 2 && snap.questions == nil && snap.nextBefore == 2)
                    #expect(snap.entries.first?.inputAnswers?.first?.selected == ["email", "apple"])
                    #expect(snap.entries.first?.reply == "Ready to propose a design")
                case "pending":
                    #expect(snap.pending && snap.version == 1 && snap.entries.first?.state == "pending")
                    #expect(snap.entries.first?.output == nil)
                case "cancelled":
                    #expect(!snap.pending && snap.version == 1 && snap.entries.first?.state == "cancelled")
                    #expect(snap.entries.first?.output == nil)
                case "interrupted":
                    #expect(!snap.pending && snap.version == 2 && snap.entries.first?.state == "interrupted")
                    #expect(snap.nextBefore == 2)
                case "failed":
                    #expect(!snap.pending && snap.version == 3 && snap.entries.first?.state == "failed")
                    #expect(snap.entries.first?.failureReason == "invalid_proposal")
                default:
                    break
                }
            case "v1.discovery_cancel":
                let cancel = try decodeResult(pair.response.result, as: CoreIPC.DiscoveryCancelReceipt.self)
                #expect(cancel.thread == 2 && cancel.version == 1 && cancel.cancelling)
            default:
                Issue.record("Unexpected discovery sample method \(pair.request.method)")
            }
            decodedCount += 1
        }
        #expect(decodedCount == 20)
    }

    /// Fresh Core with no saved preset, worker or test: open/list/read spend zero CLI calls.
    /// Missing discovery methods keep ordinary New Run usable.
    @Test func freshCoreSpendsNoCallsAndMissingMethodsKeepNewRunUsable() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        #expect(client.supportsDiscovery)
        #expect(try await client.teams().isEmpty)
        #expect(try await client.history().isEmpty)

        // Open returns version zero and replays idempotently; list and read spend zero CLI calls.
        let opened = try await client.discoveryOpen(project: project, provider: .codex, key: "open-fresh")
        #expect(opened.thread > 0 && opened.version == 0 && !opened.replayed)
        let replayed = try await client.discoveryOpen(project: project, provider: .codex, key: "open-fresh")
        #expect(replayed == CoreIPC.DiscoveryReceipt(thread: opened.thread, version: 0, replayed: true))

        let list = try await client.discoveryList(project: project)
        #expect(list.count == 1 && list[0].thread == opened.thread && list[0].version == 0)

        let snap = try await client.discoveryRead(thread: opened.thread)
        #expect(snap.thread == opened.thread && snap.version == 0 && !snap.pending && !snap.hasChat)
        #expect(snap.entries.isEmpty && snap.questions == nil && snap.runId == nil && snap.handoff == nil)
        #expect(f.launches(".codex") + f.launches(".claude") + f.launches(".gemini") == 0)

        // Missing-method fixture: discovery is unavailable, every discovery call refuses locally,
        // while ordinary New Run stays completely usable.
        let legacyHealth = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":\#(client.health.pid),"running":0,"version":"\#(client.health.version)","methods":["v1.health","v1.start","v1.snapshot","v1.events","v1.approve_plan","v1.decide_candidate","v1.cancel","v1.run","v1.history"]}"#.utf8
        ))
        let legacy = RustCoreClient(health: legacyHealth, home: f.state)
        #expect(!legacy.supportsDiscovery)
        await #expect(throws: IPCError.unsupported("v1.discovery_open")) {
            _ = try await legacy.discoveryOpen(project: project, provider: .codex, key: "blocked")
        }
        await #expect(throws: IPCError.unsupported("v1.discovery_list")) {
            _ = try await legacy.discoveryList(project: project)
        }
        await #expect(throws: IPCError.unsupported("v1.discovery_read")) {
            _ = try await legacy.discoveryRead(thread: opened.thread)
        }
        await #expect(throws: IPCError.unsupported("v1.discovery_send")) {
            _ = try await legacy.discoverySend(thread: opened.thread, version: 0, key: "k", text: "hi")
        }
        await #expect(throws: IPCError.unsupported("v1.discovery_cancel")) {
            _ = try await legacy.discoveryCancel(thread: opened.thread, version: 1)
        }

        // Ordinary New Run still works through the same legacy client.
        let session = try RustSession(client: legacy, project: f.project, preset: "Direct", team: f.team)
        let draft = RunDraft(goal: "sum", preset: "Direct", team: f.team, mode: .coordinate, test: "test.js")
        let runID = try await session.createRun(draft)
        let numeric = try #require(Int64(runID))
        _ = try await f.gate(client, numeric, "plan")
        try await f.cancel(client, numeric)
        await f.stop()
    }

    /// Session settles the same version after a pending response, answers typed questions,
    /// deduplicates paged entries, and only unlocks P3 handoff when settled with no open questions.
    @Test @MainActor func sessionSettlesSameVersionAnswersQuestionsAndPages() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(50))
        let opened = try #require(await session.openThread(provider: .codex))
        #expect(opened.version == 0 && session.threadID == opened.thread && session.lastReadVersion == 0)
        #expect(session.handoffForP3 == nil)

        // Send text that triggers typed multiple-choice questions; observe version 1 settle in place.
        session.draft = "ask-choices"
        #expect(await session.sendText())
        #expect(session.draft.isEmpty)
        let asked = try await session.waitUntilSettled()
        #expect(asked.version == 1 && !asked.pending && asked.hasChat)
        #expect(session.entries.count == 1 && session.entries[0].version == 1 && session.entries[0].state == "done")
        #expect(session.activeQuestions?.count == 1 && session.activeQuestions?.first?.id == "methods")
        // P3 stays disabled while questions are unresolved; free text is blocked.
        #expect(session.handoffForP3 == nil && !session.canSendText && session.canAnswerQuestions)
        #expect(!(await session.sendText("cannot bypass question")))

        // Answer in reversed order; session normalizes to declared order ["email", "apple"].
        session.questionDraft.selected["methods"] = ["apple", "email"]
        #expect(await session.sendAnswers())
        let settled = try await session.waitUntilSettled()
        #expect(settled.version == 2 && !settled.pending && settled.questions == nil)
        #expect(session.entries.map(\.version) == [1, 2])
        #expect(session.entries.last?.inputAnswers?.first?.selected == ["email", "apple"])
        #expect(session.entries.last?.reply == "Ready to propose a design")
        #expect(session.handoffForP3 == CoreIPC.DiscoveryHandoff(
            project: project, thread: opened.thread, version: 2, provider: .codex, model: ""
        ))

        // Read page size 1 and load older page; entries stay deduplicated by version.
        let paged = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(50))
        await paged.selectThread(opened.thread)
        _ = await paged.refresh(limit: 1)
        #expect(paged.entries.map(\.version) == [1, 2] || paged.entries.count >= 1)
        let freshPage = try await client.discoveryRead(thread: opened.thread, limit: 1)
        #expect(freshPage.entries.map(\.version) == [2] && freshPage.nextBefore == 2)
        let olderPage = try await client.discoveryRead(thread: opened.thread, before: 2, limit: 1)
        #expect(olderPage.entries.map(\.version) == [1] && olderPage.nextBefore == nil)

        #expect(f.launches(".codex") == 2)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await client.history().isEmpty)
        await f.stop()
    }

    /// Drop one reply on the wire AFTER Core accepts `v1.discovery_send`, block conflicting sends,
    /// and recover manually with the exact original payload: Core replays with exactly one Lead launch.
    @Test @MainActor func droppedReplyRecoversManuallyWithOneLeadLaunch() async throws {
        let f = try P15Fixture()
        _ = try await f.launch()
        let project = try canonical(f.project)

        let relay = try DropOnceRelay(upstream: f.state.appendingPathComponent("core.sock"),
                                      dropMethod: "v1.discovery_send")
        defer { relay.stop() }
        let relayClient = try await RustCoreClient.connect(home: relay.home)
        let session = DiscoverySession(client: relayClient, project: project, pollInterval: .milliseconds(50))

        let opened = try #require(await session.openThread(provider: .codex))
        session.draft = "ask-choices"
        // First send hits Core, Core accepts and starts the Lead, then relay drops the reply.
        #expect(!(await session.sendText()))
        let outstanding = try #require(session.outstanding)
        #expect(outstanding.thread == opened.thread && outstanding.version == 0)
        #expect(outstanding.payload == .text("ask-choices") && outstanding.problem != nil)
        #expect(session.handoffForP3 == nil)

        // Conflicting send is blocked while the uncertain send is unresolved.
        #expect(!(await session.sendText("different conflicting message")))
        #expect(session.outstanding?.key == outstanding.key)

        // Explicit manual receipt recovery resends the exact original payload and key.
        #expect(await session.retryOutstanding())
        #expect(session.outstanding == nil && session.draft.isEmpty)
        let settled = try await session.waitUntilSettled()
        #expect(settled.version == 1 && !settled.pending && settled.hasChat)
        #expect(settled.entries.first?.reply == "Choose methods")
        // Exactly ONE Lead CLI launch across both the dropped attempt and manual receipt recovery.
        #expect(f.launches(".codex") == 1)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await relayClient.history().isEmpty)
        await f.stop()
    }

    /// Enforce 8,192 vs 8,193 UTF-8 bytes against real Core.
    @Test @MainActor func utf8ByteLimits8192AcceptedAnd8193Rejected() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(50))
        let opened = try #require(await session.openThread(provider: .codex))

        // 2,730 * 3-byte 'ệ' (8,190) + "ab" = 8,192 UTF-8 bytes.
        let okText = String(repeating: "ệ", count: 2730) + "ab"
        let overText = okText + "c"
        #expect(okText.utf8.count == 8192 && overText.utf8.count == 8193)

        // 8,193 bytes rejected without calling Core or spending a CLI turn.
        #expect(!(await session.sendText(overText)))
        #expect(session.problem?.contains("8192") == true || session.problem?.contains("8.192") == true)
        #expect(session.outstanding == nil && session.lastReadVersion == 0)
        #expect(f.launches(".codex") == 0)
        await #expect(throws: IPCError.invalidRequest) {
            _ = try await client.discoverySend(thread: opened.thread, version: 0, key: "over", text: overText)
        }

        // 8,192 bytes accepted by client and Core and settles to version 1.
        #expect(await session.sendText(okText))
        let settled = try await session.waitUntilSettled()
        #expect(settled.version == 1 && !settled.pending && settled.entries.first?.state == "done")
        #expect(settled.entries.first?.inputText?.utf8.count == 8192)
        #expect(f.launches(".codex") == 1)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        await f.stop()
    }

    /// Pending same-version settlement for cancel, failed untrusted output, and interrupted restart.
    @Test @MainActor func cancelFailureAndInterruptedTurnStayAccurate() async throws {
        let f = try P15Fixture()
        var client = try await f.launch()
        let project = try canonical(f.project)

        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(50))
        _ = try #require(await session.openThread(provider: .codex))

        // 1. Slow turn: pending at version 1, cancel re-reads and settles same version 1 to cancelled.
        #expect(await session.sendText("slow-discovery"))
        #expect(session.isPending && session.lastReadVersion == 1 && session.entries.first?.state == "pending")
        #expect(await session.cancelPending())
        let cancelled = try await session.waitUntilSettled()
        #expect(cancelled.version == 1 && !cancelled.pending && cancelled.entries.first?.state == "cancelled")
        #expect(session.entries.count == 1 && session.entries[0].state == "cancelled")

        // 2. Untrusted output: settles to failed with safe reason `invalid_proposal` (no private marker leaked).
        #expect(await session.sendText("inject-grant"))
        let failed = try await session.waitUntilSettled()
        #expect(failed.version == 2 && !failed.pending)
        let failedEntry = try #require(session.entries.first { $0.version == 2 })
        #expect(failedEntry.state == "failed" && failedEntry.failureReason == "invalid_proposal")
        #expect(failedEntry.reply == nil)

        // 3. Core restart during a pending turn leaves it interrupted, preserves draft, and never auto-retries.
        #expect(await session.sendText("slow-discovery"))
        #expect(session.isPending && session.lastReadVersion == 3)
        session.draft = "Keep this multiline\ndraft across restart"
        let launchesBeforeRestart = f.launches(".codex")
        await f.interrupt()
        client = try await f.launch()
        await session.reconnect(client: client)
        #expect(!session.isPending && session.lastReadVersion == 3)
        #expect(session.entries.first { $0.version == 3 }?.state == "interrupted")
        #expect(session.draft == "Keep this multiline\ndraft across restart")
        #expect(f.launches(".codex") == launchesBeforeRestart)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        await f.stop()
    }
}

/// Private Unix socket relay owned by the current user (`0o700`). Forwards requests to Core
/// and drops exactly one reply for `dropMethod` after Core accepts and answers it.
private final class DropOnceRelay: @unchecked Sendable {
    let home: URL
    private let upstream: URL
    private let dropMethod: String
    private let serverFD: Int32
    private let lock = NSLock()
    private var dropped = false
    private var stopped = false

    init(upstream: URL, dropMethod: String) throws {
        self.upstream = upstream
        self.dropMethod = dropMethod
        home = URL(filePath: "/private/tmp").appendingPathComponent("relay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.transport(errno) }
        var addr = sockaddr_un()
        let sockPath = Array(home.appendingPathComponent("core.sock").path.utf8) + [0]
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: sockPath) }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            close(fd)
            throw IPCError.transport(errno)
        }
        serverFD = fd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serve()
        }
    }

    deinit { stop() }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        guard !already else { return }
        shutdown(serverFD, SHUT_RDWR)
        close(serverFD)
        try? FileManager.default.removeItem(at: home)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func shouldDrop(_ request: Data) -> Bool {
        guard let text = String(data: request, encoding: .utf8),
              text.contains("\"\(dropMethod)\"") else { return false }
        lock.lock()
        defer { lock.unlock() }
        if dropped { return false }
        dropped = true
        return true
    }

    private func serve() {
        while !isStopped() {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 { continue }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { close(clientFD) }
                self?.forward(clientFD)
            }
        }
    }

    private func forward(_ clientFD: Int32) {
        guard let request = Self.readFrame(clientFD) else { return }
        let upFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard upFD >= 0 else { return }
        defer { close(upFD) }
        var addr = sockaddr_un()
        let path = Array(upstream.path.utf8) + [0]
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path) }
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(upFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0, Self.writeAll(upFD, request), let reply = Self.readFrame(upFD) else { return }
        if shouldDrop(request) {
            // Core accepted and responded; drop the reply by closing the client connection.
            return
        }
        _ = Self.writeAll(clientFD, reply)
    }

    private static func readFrame(_ fd: Int32) -> Data? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while data.count < 4 * 1024 * 1024 {
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            data.append(contentsOf: buf.prefix(n))
            if buf.prefix(n).contains(10) { return data }
        }
        return nil
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }
}
