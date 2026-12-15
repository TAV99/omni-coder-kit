import Foundation
import Testing
@testable import OmniCore

/// P14 against a disposable Core whose CLIs are the compiled offline doubles. No provider is called.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
@MainActor
struct RustMemoryTests {
    typealias Fixture = RustSteeringTests.Fixture
    typealias Latest = RustSteeringTests.Latest

    /// realpath keeps /private; URL.resolvingSymlinksInPath would turn /private/tmp into /tmp.
    func canonical(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func team() -> [CoreIPC.Agent] {
        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.fallbackWorkers = ["Backend"]
        return [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), backend, frontend,
                CoreIPC.Agent(name: "Review", role: .reviewer, provider: .codex)]
    }

    func until(_ s: RustSession, _ latest: Latest, seconds: Int = 30, _ ok: (DesktopState) -> Bool) async throws -> DesktopState {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            try? await s.refresh()
            if let state = await latest.state, ok(state) { return state }
            try await Task.sleep(for: .milliseconds(40))
        }
        let last = await latest.state
        Issue.record("Timed out: status \(last?.status ?? "none"), budget \(last?.contextBudget?.status ?? "none")")
        throw IPCError.invalidResponse
    }

    @Test func notesAreProjectScopedKeyedAndStaleSafe() async throws {
        let f = try Fixture()
        var client = try await f.start()
        #expect(client.supportsMemory)
        // Two projects with the same folder name never share notes.
        let a = f.tmp.appendingPathComponent("a/demo"), b = f.tmp.appendingPathComponent("b/demo")
        for dir in [a, b] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let memory = ProjectMemory(client: client, project: canonical(a))
        let other = ProjectMemory(client: client, project: canonical(b))
        await memory.refresh()
        #expect(memory.loaded && memory.notes.isEmpty && memory.pending == nil)
        let first = try #require(await memory.save("Dùng cart khi đang thanh toán 🧭", originRun: nil))
        #expect(first.version == 1 && !first.replayed && memory.notes.map(\.id) == [first.id])
        await other.refresh()
        #expect(other.notes.isEmpty)
        // Credentials are refused by Core; the list refreshes and nothing is kept pending.
        #expect(await memory.save("password=hunter2", originRun: nil) == nil)
        #expect(memory.problem != nil && memory.pending == nil && memory.notes.count == 1)

        // A lost reply: the command was saved first and already reached Core.
        let lost = client.noteKeys.reserve(.save, project: canonical(a), body: "Thứ hai", originRun: nil)
        let reached = try await client.saveNote(project: canonical(a), key: lost.key, body: "Thứ hai", originRun: nil, id: nil, version: nil)
        await f.stop()
        client = try await f.start()
        let reopened = ProjectMemory(client: client, project: canonical(a))
        #expect(reopened.pending?.key == lost.key && reopened.pending?.problem != nil)
        let replay = try #require(await reopened.resend())
        #expect(replay.replayed && replay.id == reached.id && reopened.notes.count == 2 && reopened.pending == nil)
        // Paging is newest first with an exclusive cursor.
        let one = try await client.memory(project: canonical(a), limit: 1)
        #expect(one.hasMore && one.items.map(\.id) == [reached.id] && one.nextBefore == reached.id)
        let rest = try await client.memory(project: canonical(a), before: one.nextBefore, limit: 1)
        #expect(rest.items.map(\.id) == [first.id])

        // A stale editor keeps its draft; the list shows the newer version.
        let note = try #require(reopened.notes.first { $0.id == first.id })
        _ = try await client.saveNote(project: canonical(a), key: "elsewhere", body: "Sửa ở nơi khác", originRun: nil, id: note.id, version: 1)
        let draft = "Bản nháp của tôi"
        #expect(await reopened.save(draft, originRun: nil, editing: note) == nil)
        #expect(reopened.problem?.contains("bản nháp") == true && reopened.notes.first { $0.id == note.id }?.version == 2)
        let current = try #require(reopened.notes.first { $0.id == note.id })
        #expect(try #require(await reopened.save(draft, originRun: nil, editing: current)).version == 3)

        // Forget, then replay it after deletion: the old receipt, nothing recreated.
        let target = try #require(reopened.notes.first { $0.id == note.id })
        let command = client.noteKeys.reserve(.forget, project: canonical(a), id: target.id, version: target.version)
        let gone = try await client.forgetNote(project: canonical(a), id: target.id, version: target.version, key: command.key)
        #expect(gone.digest == nil && gone.version == 3)
        // The app restarts with the saved forget command and resends it.
        let relaunched = ProjectMemory(client: client, project: canonical(a))
        let again = try #require(await relaunched.resend())
        #expect(again.replayed && !relaunched.notes.contains { $0.id == note.id })
        // A conflicting command under an earlier key is refused.
        await #expect(throws: (any Error).self) {
            try await client.saveNote(project: canonical(a), key: lost.key, body: "khác", originRun: nil, id: nil, version: nil)
        }
        await f.stop()
    }

    @Test func leadReadsOnlyTheSelectionAndADraftNeedsAReviewedSave() async throws {
        let f = try Fixture()
        var client = try await f.start()
        let project = canonical(f.project)
        let memory = ProjectMemory(client: client, project: project)
        let note = try #require(await memory.save("ReviewSecret-14 🌱 \"giỏ hàng\"", originRun: nil))
        _ = await memory.save("unselected-14", originRun: nil)
        try await client.saveTeam("Notes", team: team())
        let s = try RustSession(client: client, project: f.project, preset: "Notes", team: try await client.team("Notes"),
                                mode: .coordinate(test: "test.js"))
        let latest = Latest()
        let reader = Task { for await e in s.events { if case .desktop(let st, _) = e.payload { await latest.set(st) } } }
        defer { reader.cancel() }
        var draft = RunDraft(goal: "p14-memory", preset: "Notes", team: team(), mode: .coordinate, test: "test.js")
        draft.leadNotes = [CoreIPC.NoteRef(id: note.id, version: note.version, digest: try #require(note.digest))]
        let runID = try await s.createRun(draft)
        let id = try #require(Int64(runID))
        let planned = try await until(s, latest) { $0.gate?.kind == "plan" && $0.contextBudget?.status == "ready" }
        let budget = try #require(planned.contextBudget)
        #expect(budget.includedNoteIds == [note.id] && planned.leadNotes == draft.leadNotes)
        #expect(budget.orderedSections.map(\.bytes).reduce(0, +) == budget.serializedBytes)
        #expect((budget.estimatedTokens ?? 0) == ((budget.promptBytes ?? 0) + 3) / 4)

        func answers(_ count: Int) async throws -> CoreIPC.Conversation {
            let end = ContinuousClock.now + .seconds(30)
            var conversation = try await client.conversation(id)
            while conversation.items.filter({ $0.answer != nil }).count < count, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(80))
                conversation = try await client.conversation(id)
            }
            return conversation
        }
        try await s.sendChat(runID: runID, text: "Tiếp tục 🧭")
        let first = try await answers(1)
        let chatBudget = try await client.contextBudget(id)
        #expect(first.items.first?.answer == "remembered-14 \(chatBudget.serializedBytes ?? -1)")
        // The draft goes through ordinary keyed chat; nothing is saved by itself.
        try await s.sendChat(runID: runID, text: MemoryText.draftRequest)
        let conversation = try await answers(2)
        let drafted = try await client.contextBudget(id)
        #expect(drafted.includedMessageIds == [Int64(first.items[0].messageId)]
                && drafted.messageId == conversation.items.last.map { Int64($0.messageId) })
        #expect(conversation.items.last?.question == MemoryText.draftRequest && conversation.items.last?.answer == "Reviewed draft")
        await memory.refresh()
        #expect(memory.notes.count == 2)
        // Nothing Core returns for the run carries the note body.
        let timeline = try await client.timeline(id, after: 0, through: try await client.snapshot(id).throughSeq)
        #expect(!timeline.items.map(\.text).joined().contains("ReviewSecret-14"))
        #expect(!String(describing: try await client.contextBudget(id)).contains("ReviewSecret-14"))

        // Revoking the selection blocks the next Lead turn; recovery reports changed inputs.
        let selected = try #require(memory.notes.first { $0.id == note.id })
        _ = await memory.forget(selected)
        try await s.sendChat(runID: runID, text: "revoked")
        let blocked = try await until(s, latest) { $0.contextBudget?.status == "selection_changed" }
        #expect(blocked.contextBudget?.leadNotes == draft.leadNotes)
        await f.stop()
        client = try await f.start()
        #expect(try await client.recoveryStatus(id).state == "inputs_changed")
        await f.stop()
    }
}
