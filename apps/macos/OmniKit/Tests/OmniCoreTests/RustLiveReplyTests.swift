import Foundation
import Testing
@testable import OmniCore

/// K3a: the app follows a reply while the real Core streams a scripted CLI.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustLiveReplyTests {
    /// Core, with a `claude` that writes its reasoning and reply in timed pieces.
    @MainActor private func open(_ f: P15Fixture) async throws -> DiscoverySession {
        let claude = f.home.appendingPathComponent(".local/bin/claude")
        try FileManager.default.removeItem(at: claude)
        try P15Fixture.run("/usr/bin/cc", [f.root.appendingPathComponent("tests/fixtures/k3_live.c").path, "-o", claude.path])
        let client = try await f.launch()
        try #require(client.supportsDiscoveryPreview)
        let resolved = try #require(realpath(f.project.path, nil))
        defer { free(resolved) }
        let session = DiscoverySession(client: client, project: String(cString: resolved))
        _ = try #require(await session.openThread(provider: .claude))
        return session
    }

    @MainActor private func wait(_ session: DiscoverySession, until check: (DiscoverySession) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !check(session) {
            try #require(ContinuousClock.now < deadline, "phase \(String(describing: session.live?.phase)) pending \(session.isPending)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test @MainActor func aReplyIsReadableBeforeItsTurnEnds() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        #expect(await session.sendText("k3-live"))
        try await wait(session) { $0.live?.phase == .thinking }
        #expect(session.isPending && session.live?.thinking.isEmpty == false && session.live?.text.isEmpty == true)
        try await wait(session) { $0.live?.text.hasPrefix("Xin chào 😀") == true }
        // Core has not saved the reply yet.
        #expect(session.isPending && session.entries.last?.reply == nil)

        try await wait(session) { !$0.isPending }
        let entry = try #require(session.entries.last)
        #expect(entry.state == "done" && entry.reply?.hasSuffix("Finished") == true)
        #expect(session.live == nil && session.thoughts[entry.version]?.text.contains("working") == true)
        // Reasoning belongs to the open conversation only.
        session.startNew()
        #expect(session.thoughts.isEmpty)
        await f.stop()
    }

    @Test @MainActor func cancellingLeavesNothingPartial() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        #expect(await session.sendText("k3-hold"))
        try await wait(session) { $0.live?.text.isEmpty == false }
        #expect(await session.cancelPending())
        try await wait(session) { !$0.isPending }
        #expect(session.entries.last?.state == "cancelled")
        #expect(session.live == nil && session.thoughts.isEmpty)
        await f.stop()
    }

    @Test @MainActor func aFailureSaysWhy() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        #expect(await session.sendText("k3-status-403"))
        try await wait(session) { !$0.isPending }
        let entry = try #require(session.entries.last)
        #expect(entry.state == "failed" && entry.failureReason == "access_denied" && entry.failureStatus == 403)
        #expect(session.live == nil && session.thoughts.isEmpty)
        // The same message can go out again.
        #expect(session.canSendText)
        await f.stop()
    }
}
