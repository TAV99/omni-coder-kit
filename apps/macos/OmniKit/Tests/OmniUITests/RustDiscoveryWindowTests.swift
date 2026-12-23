import Darwin
import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// Lead P2 window integration tests against a real disposable Rust Core and P15 CLI doubles.
/// Covers competing windows, stale answers, lost receipts, cancellation, restart reconnect,
/// project switch/replacement, late-reply rejection, zero runs and zero worker launches.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustDiscoveryWindowTests {
    @Test func twoWindowsCompeteOnAnswersAndStaleWindowRefreshesWithoutResubmit() async throws {
        let f = try WindowDiscoveryFixture()
        let client = try await f.launch()
        let canonicalA = try f.canonical(f.project)

        // Two independent windows on the same project with no preset, worker or test.
        let first = try await RustWindow.open(f.project, home: f.state)
        let second = try await RustWindow.open(f.project, home: f.state)
        let d1 = try #require(first.workspace.discovery)
        let d2 = try #require(second.workspace.discovery)
        #expect(first.workspace.supportsDiscovery && first.model.run == nil && second.model.run == nil)

        // Window 1 opens a thread (0 CLI calls) and sends a prompt that asks typed questions.
        let opened = try #require(await d1.openThread(provider: .codex))
        #expect(opened.version == 0 && f.launches(".codex") == 0)
        d1.draft = "ask-choices"
        #expect(await d1.sendText())
        let asked = try await d1.waitUntilSettled()
        #expect(asked.version == 1 && d1.activeQuestions?.first?.id == "methods")
        #expect(d1.handoffForP3 == nil)

        // Window 2 opens the same thread and sees the open question group at version 1.
        await d2.selectThread(opened.thread)
        #expect(d2.lastReadVersion == 1 && d2.activeQuestions?.first?.id == "methods")

        // Window 1 answers first and settles at version 2.
        d1.questionDraft.selected["methods"] = ["apple", "email"]
        #expect(await d1.sendAnswers())
        let settled = try await d1.waitUntilSettled()
        #expect(settled.version == 2 && d1.activeQuestions == nil)
        #expect(d1.handoffForP3 == CoreIPC.DiscoveryHandoff(
            project: canonicalA, thread: opened.thread, version: 2, provider: .codex, model: ""
        ))

        // Window 2 submits a stale answer against version 1: Core refuses, window refreshes without resubmitting.
        d2.questionDraft.selected["methods"] = ["email"]
        #expect(!(await d2.sendAnswers()))
        #expect(d2.outstanding == nil && d2.problem != nil)
        #expect(d2.lastReadVersion == 2 && d2.activeQuestions == nil)
        #expect(d2.handoffForP3?.version == 2)

        // Exactly 2 Lead launches (1 ask + 1 winning answer), 0 worker launches, 0 runs, 0 private logs.
        #expect(f.launches(".codex") == 2)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await client.history().isEmpty)
        #expect(!first.model.store.log.contains { $0.text.contains("ask-choices") || $0.text.contains("Choose methods") })
        #expect(!second.model.store.log.contains { $0.text.contains("ask-choices") || $0.text.contains("Choose methods") })
        await f.stop()
    }

    /// Chat home: the first message opens the conversation, names it and sends, in one step.
    @Test func firstMessageStartsANamedConversation() async throws {
        let f = try WindowDiscoveryFixture()
        let client = try await f.launch()
        let window = try await RustWindow.open(f.project, home: f.state)
        let chat = try #require(window.workspace.discovery)
        #expect(chat.threadID == nil && chat.canStartConversation)

        chat.draft = "   "
        #expect(!(await chat.startConversation()))
        #expect(chat.threadID == nil && chat.draft == "   ")

        chat.selectedProvider = .codex
        chat.draft = "ask-choices\nDòng thứ hai"
        #expect(await chat.startConversation())
        let first = try #require(chat.threadID)
        #expect(chat.draft.isEmpty)
        let settled = try await chat.waitUntilSettled()
        #expect(settled.title == "ask-choices" && chat.activeQuestions?.isEmpty == false)
        #expect(chat.threads.map(\.thread) == [first])
        // The naming step is bookkeeping, not part of the talk.
        #expect(chat.entries.contains { $0.op == "thread_rename" })
        #expect(chat.talk.map(\.op) == ["discovery_send"])
        #expect(f.launches(".codex") == 1)

        // Leaving for a new conversation keeps both drafts.
        chat.draft = "nháp cũ"
        chat.startNew()
        #expect(chat.threadID == nil && chat.snapshot == nil && chat.draft.isEmpty)
        chat.draft = "nháp mới"
        await chat.selectThread(first)
        #expect(chat.draft == "nháp cũ")
        chat.startNew()
        #expect(chat.draft == "nháp mới")
        #expect(f.launches(".codex") == 1)
        #expect(try await client.history().isEmpty)
        await f.stop()
    }

    /// K1: the person answers once, the turn lists what was read, and switching off stops the next read.
    @Test func theLeadReadsOnlyAfterThePersonAllowsIt() async throws {
        let f = try WindowDiscoveryFixture()
        for name in ["a.js", "b.js"] { try Data("module.exports=1;".utf8).write(to: f.project.appendingPathComponent(name)) }
        let client = try await f.launch()
        let window = try await RustWindow.open(f.project, home: f.state)
        let chat = try #require(window.workspace.discovery)
        guard client.supportsProjectRead else {
            // A Core without it: nothing is asked and Settings has no switch.
            #expect(await !chat.needsReadAnswer())
            #expect(chat.projectRead == nil && !SettingsPage.pages(client).contains(.privacy))
            await f.stop()
            return
        }
        #expect(SettingsPage.pages(client).contains(.privacy))
        #expect(await chat.needsReadAnswer())
        #expect(await chat.setProjectRead(true))
        #expect(await !chat.needsReadAnswer())

        chat.selectedProvider = .codex
        chat.draft = "k1-file:a.js"
        #expect(await chat.startConversation())
        _ = try await chat.waitUntilSettled()
        let turn = try #require(chat.talk.last)
        #expect(turn.reply == "k1-ok" && turn.projectReads.map(\.path) == ["a.js"])
        #expect(ProjectReadText.summary(turn.projectReads) == "Đã đọc 1 tệp")

        // A second window sees the saved answer. One acting on an old answer is refused, then reads Core again.
        let other = try await RustWindow.open(f.project, home: f.state)
        let second = try #require(other.workspace.discovery)
        #expect(await !second.needsReadAnswer())
        #expect(second.projectRead?.allowed == true)
        #expect(await second.setProjectRead(false))
        #expect(await !chat.setProjectRead(false))
        #expect(chat.projectRead == second.projectRead && chat.problem != nil)

        // Off is an answer too: the message still goes out, and no file is read.
        #expect(await !chat.needsReadAnswer())
        await chat.refresh()
        chat.draft = "k1-file:b.js"
        #expect(await chat.sendText())
        _ = try await chat.waitUntilSettled()
        #expect(chat.talk.last?.projectReads.isEmpty == true)
        await f.stop()
    }

    @Test func aRefusedStartKeepsTheMessageForAnotherTry() async throws {
        let f = try WindowDiscoveryFixture()
        _ = try await f.launch()
        let window = try await RustWindow.open(f.project, home: f.state)
        let chat = try #require(window.workspace.discovery)
        await f.interrupt()
        chat.draft = "giữ tin này"
        #expect(!(await chat.startConversation()))
        #expect(chat.threadID == nil && chat.draft == "giữ tin này" && chat.problem != nil)
    }

    @Test func lostReceiptRecoversExplicitlyWithOneProviderLaunch() async throws {
        let f = try WindowDiscoveryFixture()
        let direct = try await f.launch()

        let relay = try WindowDropOnceRelay(upstream: f.state.appendingPathComponent("core.sock"),
                                            dropMethod: "v1.discovery_send")
        defer { relay.stop() }

        let window = try await RustWindow.open(f.project, home: relay.home)
        let discovery = try #require(window.workspace.discovery)
        let opened = try #require(await discovery.openThread(provider: .codex))

        // First send hits Core and starts 1 Lead turn, then the relay drops the reply frame.
        let multiline = "ask-choices\nDòng thứ hai cho kiểm thử biên nhận"
        discovery.draft = multiline
        #expect(!(await discovery.sendText()))
        let uncertain = try #require(discovery.outstanding)
        #expect(uncertain.thread == opened.thread && uncertain.version == 0 && uncertain.problem != nil)
        #expect(uncertain.payload == .text(multiline))
        #expect(discovery.draft == multiline)
        #expect(discovery.handoffForP3 == nil)

        // Conflicting message is blocked while the uncertain send exists.
        #expect(!(await discovery.sendText("different message")))
        #expect(discovery.outstanding?.key == uncertain.key)

        // Explicit manual receipt recovery resends the exact original payload and replays once.
        #expect(await discovery.retryOutstanding())
        #expect(discovery.outstanding == nil && discovery.draft.isEmpty)
        let settled = try await discovery.waitUntilSettled()
        #expect(settled.version == 1 && !settled.pending && settled.questions?.count == 1)

        // One provider call total, zero worker calls, zero runs created.
        #expect(f.launches(".codex") == 1)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await direct.history().isEmpty)
        await f.stop()
    }

    @Test func cancelRestartAndReconnectPreserveDraftsWithoutAutoRetry() async throws {
        let f = try WindowDiscoveryFixture()
        var client = try await f.launch()

        let window = try await RustWindow.open(f.project, home: f.state)
        let discovery = try #require(window.workspace.discovery)
        _ = try #require(await discovery.openThread(provider: .codex))

        // Cancel a running pending turn and verify it settles in place at version 1.
        #expect(await discovery.sendText("slow-discovery"))
        #expect(discovery.isPending && discovery.lastReadVersion == 1)
        try await f.waitForLaunches(".codex", atLeast: 1)
        #expect(await discovery.cancelPending())
        let cancelled = try await discovery.waitUntilSettled()
        #expect(cancelled.version == 1 && !cancelled.pending && cancelled.entries.first?.state == "cancelled")
        #expect(f.launches(".codex") == 1)

        // Start a second slow turn, type a multiline draft, restart Core, and reconnect.
        #expect(await discovery.sendText("slow-discovery"))
        #expect(discovery.isPending && discovery.lastReadVersion == 2)
        try await f.waitForLaunches(".codex", atLeast: 2)
        discovery.draft = "Bản nháp nhiều dòng\nsau khi Core khởi động lại"
        let launchesBefore = f.launches(".codex")

        #expect(!window.workspace.coreIsDown)
        await f.interrupt()
        await window.workspace.refreshHistory()
        #expect(window.workspace.coreIsDown)
        client = try await f.launch()
        // The next periodic read finds Core again and reads the open conversation back.
        await window.workspace.refreshHistory()
        #expect(!window.workspace.coreIsDown && window.workspace.readError == nil)

        #expect(!discovery.isPending && discovery.lastReadVersion == 2)
        #expect(discovery.entries.first(where: { $0.version == 2 })?.state == "interrupted")
        #expect(discovery.draft == "Bản nháp nhiều dòng\nsau khi Core khởi động lại")
        #expect(f.launches(".codex") == launchesBefore)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await client.history().isEmpty)
        await f.stop()
    }

    @Test func projectSwitchAndDirectoryReplacementRejectLateResults() async throws {
        let f = try WindowDiscoveryFixture()
        let client = try await f.launch()
        let canonicalB = try f.canonical(f.secondProject)

        let window = try await RustWindow.open(f.project, home: f.state)
        let discovery = try #require(window.workspace.discovery)
        let openedA = try #require(await discovery.openThread(provider: .codex))
        #expect(await discovery.sendText("slow-discovery"))
        #expect(discovery.isPending && discovery.threadID == openedA.thread)

        // Start an in-flight read on project A while switching the window to project B.
        let lateRead = Task { await discovery.refresh() }
        await window.workspace.open(project: f.secondProject)
        _ = await lateRead.value

        // Late results from project A must never pollute project B.
        #expect(discovery.project == canonicalB)
        #expect(discovery.threadID == nil && discovery.snapshot == nil && discovery.entries.isEmpty)
        #expect(discovery.threads.isEmpty)

        // Cancel the slow turn on project A so the fixture shuts down cleanly.
        _ = try? await client.discoveryCancel(thread: openedA.thread, version: 1)

        // Open a thread on project B, then replace project B's directory on disk (new inode).
        let openedB = try #require(await discovery.openThread(provider: .codex))
        #expect(openedB.thread != openedA.thread)
        let moved = f.home.appendingPathComponent("project-b-moved")
        try FileManager.default.moveItem(at: f.secondProject, to: moved)
        try FileManager.default.createDirectory(at: f.secondProject, withIntermediateDirectories: false)

        // Core rejects reading the replaced directory and session surfaces a safe error.
        let readAfterReplace = await discovery.refresh()
        #expect(readAfterReplace == nil)
        #expect(discovery.problem != nil)

        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await client.history().isEmpty)
        await f.stop()
    }
}

/// Disposable P15 service and compiled CLI doubles for OmniUITests discovery window verification.
private final class WindowDiscoveryFixture: @unchecked Sendable {
    let root: URL, home: URL, state: URL, project: URL, secondProject: URL
    private var service: Process?

    init() throws {
        root = URL(filePath: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]!)
        home = URL(filePath: "/private/tmp").appendingPathComponent("p2-win-" + UUID().uuidString)
        state = home.appendingPathComponent("state")
        project = home.appendingPathComponent("project")
        secondProject = home.appendingPathComponent("project-b")
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for sub in [".codex", ".claude", ".gemini", ".local/bin", "project", "project-b", "state", "tmp"] {
            try fm.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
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
    }

    deinit {
        if service?.isRunning == true { kill(service!.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: home)
    }

    func canonical(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else { throw IPCError.invalidRequest }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func launch() async throws -> RustCoreClient {
        let p = Process()
        p.executableURL = root.appendingPathComponent("target/debug/omni-core")
        p.arguments = ["serve"]
        p.currentDirectoryURL = home
        p.environment = ["HOME": home.path, "OMNI_NATIVE_HOME": state.path,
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
        _ = await p.exited(within: .seconds(5))
    }

    func stop() async {
        guard let p = service else { return }
        service = nil
        _ = await p.stop()
    }

    func launches(_ providerDir: String) -> Int {
        let log = home.appendingPathComponent(providerDir).appendingPathComponent("pids")
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return 0 }
        return text.split(whereSeparator: \.isNewline).count
    }

    func waitForLaunches(_ providerDir: String, atLeast expected: Int, timeout: Duration = .seconds(5)) async throws {
        let end = ContinuousClock.now + timeout
        while launches(providerDir) < expected, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(launches(providerDir) >= expected)
    }
}

/// Private `0o700` Unix socket relay that drops one reply for `dropMethod` after Core accepts it.
private final class WindowDropOnceRelay: @unchecked Sendable {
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
        home = URL(filePath: "/private/tmp").appendingPathComponent("win-relay-" + UUID().uuidString)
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
        if shouldDrop(request) { return }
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
