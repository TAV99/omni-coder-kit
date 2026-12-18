import Darwin
import Foundation
import Testing
@testable import OmniCore

/// Lead P4 Part A: real Core contract tests for project thread search, rename, archive/restore,
/// fork, pinned timeline paging across reconnects, pending settlement in place, duplicate/missing
/// projection handling, and task/turn references on worker controls.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustThreadTests {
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

    /// Decode thread continuity wire pairs from `native/tests/lead/continuity.json`.
    @Test func decodesThreadContinuitySamplePairs() throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let file = root.appendingPathComponent("tests/lead/continuity.json")
        let pairs = try JSONDecoder().decode([SamplePair].self, from: Data(contentsOf: file))
        #expect(pairs.count == 11)

        var threadPairs = 0
        for pair in pairs {
            switch pair.request.method {
            case "v1.thread_rename", "v1.thread_archive":
                let receipt = try decodeResult(pair.response.result, as: CoreIPC.DiscoveryReceipt.self)
                #expect(receipt.thread > 0 && receipt.version >= 1 && !receipt.replayed)
                threadPairs += 1
            case "v1.thread_fork":
                let receipt = try decodeResult(pair.response.result, as: CoreIPC.ThreadForkReceipt.self)
                #expect(receipt.thread == 1 && receipt.version == 10 && receipt.child == 3 && !receipt.replayed)
                threadPairs += 1
            case "v1.thread_timeline":
                if let err = pair.response.error {
                    #expect(err.code == -32000 && err.message.contains("cursor"))
                } else {
                    let page = try decodeResult(pair.response.result, as: CoreIPC.ThreadTimelinePage.self)
                    #expect(page.thread == 1 && page.through == 4)
                    if pair.case == "feed" {
                        #expect(page.hasMore && page.nextAfter == 2 && page.items.count == 2)
                        #expect(page.items[0].state == "pending" && page.items[1].state == "done")
                        #expect(page.items[0].version == 1 && page.items[1].version == 1)
                    } else if pair.case == "next" {
                        #expect(!page.hasMore && page.nextAfter == 4 && page.items.count == 2)
                    }
                }
                threadPairs += 1
            default:
                break
            }
        }
        #expect(threadPairs == 6)
    }

    /// Projection handles duplicate cursors, missing cursor gaps, mismatched pinned `through`,
    /// and pending discovery entries settling in place without duplicating bubbles.
    @Test func timelineProjectionHandlesDuplicatesMissingGapsAndInPlaceSettlement() throws {
        var proj = ThreadTimelineProjection(thread: 7)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let page1 = CoreIPC.ThreadTimelinePage(
            thread: 7,
            items: [
                CoreIPC.ThreadTimelineItem(cursor: 1, at: now, version: 1, state: "pending", kind: "discovery_send"),
                CoreIPC.ThreadTimelineItem(cursor: 3, at: now, version: 1, state: "done", kind: "discovery_send"),
            ],
            through: 4,
            nextAfter: 3,
            hasMore: true
        )
        _ = try proj.apply(page1)
        #expect(proj.pinnedThrough == 4 && proj.pinnedNextAfter == 3 && proj.hasMore)
        #expect(proj.discoveryStates[1] == "done")
        #expect(proj.missingCursors == [2]) // gap at cursor 2 flagged!
        #expect(proj.nextQuery.after == 3 && proj.nextQuery.through == 4)

        // Mismatched pinned `through` is rejected.
        let badBound = CoreIPC.ThreadTimelinePage(thread: 7, items: [], through: 5, nextAfter: 5, hasMore: false)
        #expect(throws: IPCError.invalidResponse) {
            _ = try proj.apply(badBound)
        }

        // Page 2 delivers duplicate cursor 3 and cursor 4, completing the pinned sweep.
        let page2 = CoreIPC.ThreadTimelinePage(
            thread: 7,
            items: [
                CoreIPC.ThreadTimelineItem(cursor: 3, at: now, version: 1, state: "done", kind: "discovery_send"),
                CoreIPC.ThreadTimelineItem(cursor: 4, at: now, version: 2, state: "pending", kind: "design_propose"),
            ],
            through: 4,
            nextAfter: 4,
            hasMore: false
        )
        _ = try proj.apply(page2)
        #expect(proj.duplicateCursorCount == 1)
        #expect(proj.items.map(\.cursor) == [1, 3, 4])
        #expect(proj.discoveryStates[2] == "pending")
        #expect(!proj.hasMore && proj.pinnedThrough == nil && proj.tailCursor == 4)
        // After the last pinned page, polling resumes after `tailCursor` without `through`.
        #expect(proj.nextQuery.after == 4 && proj.nextQuery.through == nil)

        // Tail poll settles version 2 in place via cursor 5.
        let tail = CoreIPC.ThreadTimelinePage(
            thread: 7,
            items: [
                CoreIPC.ThreadTimelineItem(cursor: 5, at: now, version: 2, state: "done", kind: "design_propose"),
            ],
            through: 5,
            nextAfter: 5,
            hasMore: false
        )
        _ = try proj.apply(tail)
        #expect(proj.discoveryStates[2] == "done" && proj.tailCursor == 5)
    }

    /// Two linked runs on one thread, fork returning child at version 0, archive blocking active work,
    /// search across titles and private text without leaking text, and pinned paging across restart.
    @Test @MainActor func twoLinkedRunsForkArchiveSearchAndPinnedPagesAcrossRestart() async throws {
        let f = try P15Fixture()
        var client = try await f.launch()
        let project = try canonical(f.project)

        #expect(client.supportsThreadLibrary)
        try await client.saveTeam("Pool", team: f.team)

        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let opened = try #require(await session.openThread(provider: .codex))
        let thread = opened.thread

        #expect(await session.sendText("Unique private discovery phrase for search"))
        _ = try await session.waitUntilSettled()
        #expect(await session.editDesign(CoreIPC.DesignProposal(
            goal: "Sum one", approach: "Two modules", acceptance: "Sum is 3"
        )))

        // Start two successive linked runs on the same project thread.
        var linkedRunIDs: [Int64] = []
        for idx in 0..<2 {
            let snap = try #require(session.snapshot)
            let d = try #require(snap.design?.digest)
            #expect(await session.decideDesign(digest: d, decision: .approve, key: "appr-\(idx)"))
            #expect(await session.proposeTeam(preset: "Pool", test: "test.js",
                                              workers: ["Backend", "Frontend"], key: "sel-\(idx)"))
            let aDigest = try #require(session.snapshot?.assembly?.digest)
            let runID = try #require(await session.startPlan(assemblyDigest: aDigest, key: "start-\(idx)"))
            linkedRunIDs.append(runID)
            _ = try await f.gate(client, runID, "plan")

            if idx == 0 {
                // Active linked run MUST block archiving the thread!
                _ = await session.refresh()
                #expect(session.snapshot?.hasActiveLinkedRun == true)
                await #expect(throws: Error.self) {
                    _ = try await client.threadArchive(thread: thread, version: session.lastReadVersion,
                                                       key: "block-arch", archived: true)
                }
            }
            try await f.cancel(client, runID)
            if idx == 0 {
                _ = await session.refresh()
                #expect(await session.editDesign(CoreIPC.DesignProposal(
                    goal: "Sum two", approach: "Two modules", acceptance: "Sum is 3"
                ), key: "edit-2"))
            }
        }

        // Both linked runs appear in thread snapshot and timeline.
        let full = try await client.threadTimeline(thread: thread, limit: 100)
        #expect(!full.hasMore)
        for id in linkedRunIDs {
            #expect(full.items.contains { $0.runId == id && $0.seq != nil })
        }

        // Start a pinned sweep with limit 3, interrupt & restart Core mid-sweep, rename concurrently,
        // and finish the pinned sweep cleanly before reading the tail.
        var proj = ThreadTimelineProjection(thread: thread)
        let first = try await client.threadTimeline(thread: thread, limit: 3)
        let bound = first.through
        _ = try proj.apply(first)
        #expect(proj.hasMore && proj.pinnedThrough == bound)

        await f.interrupt()
        client = try await f.launch()
        await session.reconnect(client: client)
        #expect(await session.renameThread(title: "Hội thoại tổng hợp", key: "ren-1"))

        while proj.hasMore {
            let q = proj.nextQuery
            let page = try await client.threadTimeline(thread: thread, after: q.after, through: q.through, limit: 3)
            _ = try proj.apply(page)
        }
        #expect(proj.items == full.items)
        #expect(proj.missingCursors.isEmpty)
        #expect(proj.tailCursor == bound)

        // Tail poll after bound (without `through`) picks up the concurrent `thread_rename`.
        let tail = try await client.threadTimeline(thread: thread, after: proj.tailCursor)
        #expect(tail.items.contains { $0.kind == "thread_rename" })

        // Fork at version 1: child starts at version 0 with origin `{thread, 1}` and zero inherited run/design.
        let childID = try #require(await session.forkThread(atVersion: 1, title: "Nhánh thử nghiệm",
                                                            switchToChild: true, key: "fork-1"))
        #expect(childID != thread && session.threadID == childID)
        let childSnap = try #require(session.snapshot)
        #expect(childSnap.version == 0 && childSnap.design == nil && !childSnap.approved)
        #expect(childSnap.assembly == nil && childSnap.runId == nil)
        #expect(childSnap.threadOrigin == CoreIPC.ThreadOrigin(thread: thread, version: 1))

        // Archive and restore the child thread; verify search & archived filters.
        #expect(await session.archiveThread(true, key: "arch-child"))
        #expect(session.snapshot?.archived == true && session.isReadOnly)
        let activeMatches = try await client.discoveryList(project: project, query: "private discovery phrase")
        #expect(activeMatches.count == 1 && activeMatches[0].thread == thread)
        let archivedMatches = try await client.discoveryList(project: project, query: "Nhánh thử nghiệm", archived: true)
        #expect(archivedMatches.count == 1 && archivedMatches[0].thread == childID && archivedMatches[0].archived == true)

        #expect(await session.archiveThread(false, key: "restore-child"))
        #expect(session.snapshot?.archived == false && !session.isReadOnly)
        await f.stop()
    }

    /// Pending worker controls (`pause_task`, `resume_task`, `cancel_task`) on a pinned timeline page
    /// carry the exact `run_id`, `task_id` and `turn_id` without exposing question text.
    @Test func threadControlsCarryTaskAndTurnReferencesOnPinnedPage() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        try await client.saveTeam("Pool", team: f.team)
        let opened = try await client.discoveryOpen(project: project, provider: .codex, key: "ctrl-open")
        let t = opened.thread
        _ = try await client.discoverySend(thread: t, version: 0, key: "ctrl-chat", text: "private discovery phrase")
        _ = try await settled(client, thread: t)
        _ = try await client.designEdit(thread: t, version: 1, key: "ctrl-edit",
                                        design: CoreIPC.DesignProposal(goal: "dialogue-both", approach: "Two modules", acceptance: "Sum is three"))
        let edited = try await settled(client, thread: t)
        _ = try await client.designDecide(thread: t, version: edited.version, key: "ctrl-approve",
                                          digest: try #require(edited.design?.digest), decision: .approve)
        let approved = try await settled(client, thread: t)
        _ = try await client.teamPropose(thread: t, version: approved.version, key: "ctrl-team",
                                         preset: "Pool", test: "test.js",
                                         workers: ["Backend", "Frontend"], workerQuestions: true)
        let preview = try await settled(client, thread: t)
        let started = try await client.designStartPlan(thread: t, version: preview.version, key: "ctrl-start",
                                                       digest: try #require(preview.assembly?.digest))
        let runID = started.id
        let planGate = try await f.gate(client, runID, "plan")
        _ = try await client.approvePlan(runID, version: planGate.version)

        // Wait until both workers have live questions.
        let deadline = ContinuousClock.now + .seconds(15)
        var qSnap = try await client.snapshot(runID)
        while (qSnap.workerQuestions?.count ?? 0) < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            qSnap = try await client.snapshot(runID)
        }
        let questions = try #require(qSnap.workerQuestions)
        #expect(questions.count == 2)
        let target = questions[0]
        let turn = CoreIPC.Turn(taskId: target.taskId, turnId: target.turnId, paused: false, stopping: false)

        let baseline = try await client.threadTimeline(thread: t)
        try await client.control(runID, turn: turn, action: .pause)
        try await client.control(runID, turn: turn, action: .resume)

        let first = try await client.threadTimeline(thread: t, after: baseline.through, limit: 1)
        #expect(first.hasMore)
        try await client.control(runID, turn: turn, action: .cancel)

        let second = try await client.threadTimeline(thread: t, after: first.nextAfter, through: first.through)
        #expect(!second.hasMore && second.nextAfter == first.through)
        let tail = try await client.threadTimeline(thread: t, after: first.through)

        let expected: [(CoreIPC.ThreadTimelinePage, String)] = [
            (first, "pause_task"),
            (second, "resume_task"),
            (tail, "cancel_task"),
        ]
        for (page, kind) in expected {
            let item = try #require(page.items.first)
            #expect(item.kind == kind)
            #expect(item.runId == runID)
            #expect(item.taskId == target.taskId)
            #expect(item.turnId == target.turnId)
            let encoded = String(data: try JSONEncoder().encode(page), encoding: .utf8) ?? ""
            #expect(!encoded.contains("private-method"))
        }
        try await f.cancel(client, runID)
        await f.stop()
    }
}
