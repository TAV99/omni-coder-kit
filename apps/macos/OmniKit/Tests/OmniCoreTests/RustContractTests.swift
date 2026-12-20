import Foundation
import Testing
@testable import OmniCore

/// Set OMNI_CONTRACT_NATIVE to the Rust crate directory after building omni-core.
/// Only the three compiled CLI doubles under a disposable HOME receive prompts.
struct RustContractTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func roundTripThroughRust() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let fm = FileManager.default
        let tmp = URL(filePath: "/private/tmp").appendingPathComponent("ipc-" + UUID().uuidString)
        let bin = tmp.appendingPathComponent(".local/bin")
        let home = tmp.appendingPathComponent("state")
        let project = tmp.appendingPathComponent("project")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        let cc = Process()
        cc.executableURL = URL(filePath: "/usr/bin/cc")
        cc.arguments = [root.appendingPathComponent("tests/fixtures/recovery.c").path, "-o", bin.appendingPathComponent("codex").path]
        try cc.run()
        try #require(await cc.exited(within: .seconds(120)))
        try #require(cc.terminationStatus == 0)
        for name in ["agy", "claude"] {
            try fm.copyItem(at: bin.appendingPathComponent("codex"), to: bin.appendingPathComponent(name))
        }
        let files = ["a.js": "// BASE_A", "b.js": "// BASE_B",
            "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));"]
        for (path, content) in files {
            try Data(content.utf8).write(to: project.appendingPathComponent(path))
        }
        // A disposable repository with a local identity. The app itself never runs Git.
        @discardableResult func git(_ args: String...) async throws -> Int32 {
            let run = Process()
            run.executableURL = URL(filePath: "/usr/bin/git")
            run.arguments = ["-C", project.path] + args
            run.environment = ["HOME": tmp.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
            run.standardOutput = FileHandle.nullDevice
            run.standardError = FileHandle.nullDevice
            try run.run()
            guard await run.exited(within: .seconds(60)) else {
                await run.stop()
                return -1
            }
            return run.terminationStatus
        }
        try #require(try await git("init", "-q") == 0)
        try await git("config", "user.name", "Omni Test")
        try await git("config", "user.email", "omni@example.invalid")
        try await git("add", ".")
        try #require(try await git("commit", "-q", "--no-gpg-sign", "-m", "base") == 0)
        let process = Process()
        process.executableURL = root.appendingPathComponent("target/debug/omni-core")
        process.arguments = ["serve"]
        process.environment = ["HOME": tmp.path, "OMNI_NATIVE_HOME": home.path, "OMNI_LEGACY_WORKERS": "1",
                               "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        try process.run()
        defer { await process.stop() }
        for _ in 0..<100 where !fm.fileExists(atPath: home.appendingPathComponent("core.sock").path) {
            try await Task.sleep(for: .milliseconds(40))
        }
        let client = try await RustCoreClient.connect(home: home)
        #expect(client.health.supports("v1.snapshot"))
        #expect(!client.health.supports("v1.integrate"))
        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.fallbackWorkers = ["Backend"]
        let team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex),
                    backend, frontend, CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)]
        try await client.saveTeam("Team", team: team)
        #expect(try await client.teams() == ["Team"])
        let roster = try await client.team("Team")
        #expect(roster[2].fallbackWorkers == ["Backend"])
        let job = try CoreIPC.Job(key: "swift-1", project: project, goal: "Tính tổng", team: roster,
                                   mode: .coordinate(test: "test.js"))
        let start = try await client.start(job)
        #expect(!start.replayed)
        let retry = try await client.start(job)
        #expect(retry.replayed && retry.id == start.id)
        var snapshot = try await client.snapshot(start.id)
        let deadline = ContinuousClock.now + .seconds(20)
        while snapshot.run.status == "running", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(80))
            snapshot = try await client.snapshot(start.id)
        }
        try #require(snapshot.run.status == "awaiting_human", "\(snapshot.run.error ?? "no diagnostic")")
        #expect(snapshot.run.mode == .coordinate(test: "test.js"))
        #expect(snapshot.run.reviewer?.name == "QA")
        let graph = try #require(snapshot.graph)
        #expect(graph.revision == 1 && graph.retriesRemaining == 1)
        #expect(graph.exhaustedProviders == [.agy])
        let second = try #require(graph.tasks.first { $0.id == "b" })
        #expect(second.worker == "Frontend" && second.executor == "Backend")
        #expect(second.taskAttempt == 2 && second.dependsOn == ["a"])
        let cursor = CoreIPC.Cursor(runID: start.id)
        let events = try await client.events(after: cursor, through: snapshot)
        #expect(events.count > 8 && events.last?.seq == snapshot.throughSeq)
        #expect(events.filter { $0.kind == "task_started" && $0.taskID == "a" }.count == 1)
        let revised = try #require(events.compactMap(\.revision).first)
        #expect(revised.changes.first?.worker == "Backend")
        #expect(revised.retriesRemaining == 1)
        #expect(events.compactMap(\.testEvidence).first?.test == "test.js")
        let logs = events.map { $0.activity(in: snapshot.run) }
        #expect(logs.contains { $0.kind == .quota })
        #expect(!logs.contains { $0.text.contains("module.exports") || $0.raw != nil })
        #expect(events.contains { $0.kind == "review_approved" })
        #expect(try await client.history().first?.goal == "Tính tổng")
        #expect(try await client.run(start.id).status == snapshot.run.status)
        #expect(try await client.graph(start.id).workspaceDigest == graph.workspaceDigest)
        #expect(try await client.handoff(start.id).isEmpty == false)
        // P9 cards: paged with one through_seq, merged by card ID, reassignment kept on one card.
        #expect(client.health.supports("v1.agents"))
        let firstPage = try await client.agents(start.id, limit: 1)
        #expect(firstPage.hasMore && firstPage.cards.count == 1 && firstPage.lead == "Lead")
        let secondPage = try await client.agents(start.id, through: firstPage.throughSeq, after: firstPage.nextAfter, limit: 1)
        #expect(secondPage.throughSeq == firstPage.throughSeq && secondPage.cards.first?.firstSeq ?? 0 > firstPage.cards[0].firstSeq)
        let deck = try await client.allAgents(start.id)
        #expect(deck.throughSeq == snapshot.throughSeq)
        #expect(deck.cards.map(\.cardId) == ["worker:a", "worker:b", "reviewer:review"])
        let moved = try #require(deck.cards.first { $0.cardId == "worker:b" })
        #expect(moved.owner == "Frontend" && moved.executor == "Backend" && moved.dependsOn == ["a"] && moved.wave == 2)
        #expect(moved.attempts.map(\.executor) == ["Frontend", "Backend"] && moved.attempts.first?.reason == "quota")
        #expect(moved.attempts.last?.configuredProvider == "claude" && moved.attempts.last?.state == "completed")
        let review = try #require(deck.cards.last)
        #expect(review.isReviewer && review.taskId == nil && review.attempts.allSatisfy { $0.turnId == nil })
        #expect(review.attempts.contains { !$0.observations.isEmpty })
        // A pinned page stays the same on a new connection; a cursor past the end is refused.
        let again = try await RustCoreClient.connect(home: home).allAgents(start.id)
        #expect(again == deck)
        let early = try await client.agents(start.id, through: moved.firstSeq)
        #expect(early.cards.last?.cardId == "worker:b" && early.cards.allSatisfy { !$0.isReviewer })
        await #expect(throws: (any Error).self) { try await client.agents(start.id, through: snapshot.throughSeq + 1) }
        // No private payloads: card JSON carries no source, instructions or test text.
        let encoded = String(decoding: try JSONEncoder().encode(deck), as: UTF8.self)
        #expect(!encoded.contains("module.exports") && !encoded.contains("Tính tổng") && !encoded.contains("node:test"))
        let reconnect = try await RustCoreClient.connect(home: home)
        let saved = CoreIPC.Cursor(runID: start.id, after: snapshot.throughSeq)
        #expect(try await reconnect.events(after: saved, through: snapshot).isEmpty)
        let desktop = try RustSession(client: client, project: project, preset: "Team", team: roster,
                                      mode: .coordinate(test: "test.js"), manualRecovery: true)
        var manualDraft = RunDraft(goal: "manual-check", preset: "Team", team: roster, mode: .coordinate,
                                   test: "test.js", manualRecovery: true)
        manualDraft.executionPolicy = .init(workspace: .gitWorktree)
        let runID = try await desktop.createRun(manualDraft)
        let numericID = try #require(Int64(runID))
        func wait(_ kind: String) async throws -> CoreIPC.Snapshot {
            let until = ContinuousClock.now + .seconds(15)
            var view = try await client.snapshot(numericID)
            while view.gate?.kind != kind && view.run.status != kind && view.run.status == "running" && ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(50))
                view = try await client.snapshot(numericID)
            }
            try #require(view.gate?.kind == kind || view.run.status == kind, "\(view.run.error ?? kind)")
            try await desktop.refresh()
            return view
        }
        var store = RunStore()
        var stream = desktop.events.makeAsyncIterator()
        let initial = try await wait("plan")
        try #require(initial.graph?.tasks.isEmpty == true)
        if let event = await stream.next() { store.apply(event) }
        #expect(store.desktop?.reviewer == "QA")
        #expect(store.desktop?.run.stage == .plan && store.tasks.count == 2)
        let shown = try #require(store.desktop?.plan?.version)
        #expect(store.desktop?.plan?.reviewer == "QA")
        // A stale version is refused locally and by Core.
        await #expect(throws: (any Error).self) { try await desktop.submitPlan(runID: runID, version: shown + 1) }
        await #expect(throws: IPCError.self) { try await client.approvePlan(numericID, version: shown + 1) }
        try await desktop.submitPlan(runID: runID, version: shown)
        _ = try await wait("recovery")
        if let event = await stream.next() { store.apply(event) }
        #expect(store.desktop?.gate?.options == ["Backend"])
        let recovery = try #require(store.desktop?.gate)
        #expect(store.desktop?.graph?.nodes.first { $0.id == "a" }?.status == "completed")
        await #expect(throws: (any Error).self) {
            try await desktop.recover(runID: runID, version: recovery.version + 1, taskID: "b", worker: "Backend")
        }
        try await desktop.recover(runID: runID, version: recovery.version, taskID: "b", worker: "Backend")
        _ = try await wait("correction")
        if let event = await stream.next() { store.apply(event) }
        #expect(store.reviews["b"]?.mustFix.first?.id == "F1")
        let correction = try #require(store.desktop?.gate)
        // IDs must belong to the displayed task and exist on the gate.
        await #expect(throws: (any Error).self) {
            try await desktop.correct(runID: runID, version: correction.version, taskID: "a", findingIDs: ["F1"], note: "")
        }
        await #expect(throws: (any Error).self) {
            try await desktop.correct(runID: runID, version: correction.version, taskID: "b", findingIDs: ["F9"], note: "")
        }
        let workspaces = try await desktop.taskWorkspaces(runID: runID)
        let turn = try #require(workspaces.items.last { $0.taskId == "b" })
        #expect(store.desktop?.completionWaves?[turn.seq] != nil)
        let diff = try await desktop.taskDiff(runID: runID, seq: turn.seq, path: "b.js")
        try #require(diff.diff.contains("+module.exports=2;"))
        // The offline Lead and reviewer require this exact phrase, present only in the chip.
        let chip = InlineFeedback(seq: turn.seq, path: diff.path, side: .new, line: 1, comment: "Please verify")
        let note = try InlineFeedback.note("", comments: [chip])
        try await desktop.correct(runID: runID, version: correction.version, taskID: "b", findingIDs: ["F1"], note: note)
        let reviewed = try await wait("awaiting_human")
        if let event = await stream.next() { store.apply(event) }
        #expect(store.desktop?.run.stage == .accept)
        #expect(store.desktop?.testReport?.contains("passed count 1") == true)
        #expect(reviewed.graph?.tasks.first(where: { $0.id == "a" })?.reused == true)
        // One run-level candidate. Tasks never host its files.
        #expect(store.tasks.values.allSatisfy { $0.draft == nil })
        let candidate = try #require(store.desktop?.candidate)
        #expect(candidate.files.count == 2 && Set(candidate.files.map(\.path)).count == 2)
        #expect(candidate.testedDigest != nil && candidate.testedDigest != candidate.reviewedDigest)
        #expect(candidate.test == "test.js" && candidate.decision == .pending)
        #expect(store.desktop?.validation.tests == .passed)
        #expect(try await client.integrationStatus(numericID).canPreview)
        await #expect(throws: (any Error).self) { try await desktop.acceptProposal(taskID: "b") }
        await #expect(throws: (any Error).self) { try await desktop.decideCandidate(runID: runID, digest: "stale", accept: true) }
        try await desktop.decideCandidate(runID: runID, digest: candidate.reviewedDigest, accept: true)
        try await desktop.refresh()
        if let event = await stream.next() { store.apply(event) }
        #expect(store.desktop?.run.stage == .ship && store.missedEvents == 0)
        #expect(store.desktop?.candidate?.decision == .accepted)
        let copied = try await desktop.acceptedPatch(runID: runID)
        // P2: Core's export state, both digests, and a hash-checked export of the same bytes.
        let ship = try await client.ship(numericID)
        #expect(ship.state == "ready" && ship.canExport)
        #expect(ship.digest == candidate.reviewedDigest && ship.testedDigest == candidate.testedDigest)
        #expect(store.desktop?.ship?.state == "ready")
        let exported = try await client.exportPatch(numericID, digest: try #require(ship.digest))
        #expect(exported.verified && exported.patch == copied)
        await #expect(throws: (any Error).self) { try await client.exportPatch(numericID, digest: try #require(ship.testedDigest)) }
        // P1: project-filtered history, project list, timeline pages, routes and provider observations.
        let canonical = try #require(snapshot.run.project as String?)
        let runs = try await client.history(project: canonical, limit: 1)
        #expect(runs.count == 1 && runs.first?.id == numericID && runs.first?.mode == "coordinate")
        #expect(try await client.history(project: canonical, before: numericID).first?.id == start.id)
        #expect(try await client.projects().map(\.project) == [canonical])
        var after: Int64 = 0
        var items: [CoreIPC.TimelineItem] = []
        var bound: Int64?
        while true {
            // Pin later pages to the first page's upper bound.
            let page = try await client.timeline(start.id, after: after, through: bound, limit: 3)
            bound = bound ?? page.throughSeq
            #expect(page.throughSeq == bound)
            items += page.items
            after = page.nextAfter
            if !page.hasMore { break }
        }
        #expect(after == snapshot.throughSeq)
        let lines = items.map { $0.activity(in: snapshot.run).text }
        #expect(lines.contains { $0.hasPrefix("Đồ thị sửa: b → Backend (từ Frontend)") })
        #expect(lines.contains { $0.contains("bỏ qua") || $0.contains("hết hạn mức") })
        #expect(!lines.contains { $0.contains("module.exports") })
        #expect(Set(items.map(\.seq)).count == items.count)
        #expect(try await client.providers(run: start.id)[.agy]?.quota == "exhausted")
        #expect(try await client.providers()[.codex]?.available == true)
        #expect(reviewed.roles?.lead?.provider == .codex && reviewed.roles?.reviewer?.name == "QA")
        let inventory = try await client.extensions(project: canonical, team: roster)
        #expect(inventory.agents.count == 4 && inventory.sources["skills"] == "absent")
        #expect(inventory.agents["Frontend"]?.fallbackWorkers == ["Backend"])
        let destination = tmp.appendingPathComponent("out.patch")
        try await desktop.exportPatch(runID: runID, to: destination)
        #expect(try String(contentsOf: destination, encoding: .utf8).contains("diff --git a/b.js b/b.js"))
        // Copy and Save both use Core patch bytes.
        #expect(try String(contentsOf: destination, encoding: .utf8) == copied)
        #expect(try await client.run(numericID).status == "awaiting_human")
        // P3: Git readiness and offline drafts. Nothing is committed: that needs a person at a terminal.
        let gitReady = try await client.gitStatus(numericID)
        #expect(gitReady.state == "ready" && gitReady.canCommit && gitReady.digest == ship.digest)
        #expect(gitReady.command == "omni-core git-commit \(numericID) \(try #require(ship.digest))")
        let branch = try #require(gitReady.branch)
        #expect(branch.hasPrefix("codex/omni-\(numericID)-") && gitReady.head?.count == 40 && gitReady.commit == nil)
        #expect(store.desktop?.git?.state == "ready")
        let draft = try await client.shipDraft(numericID, digest: try #require(ship.digest))
        #expect(draft.suggestedBranch == branch && draft.testedDigest == ship.testedDigest && !draft.published)
        #expect(draft.pullRequest.body.contains("b.js") && !draft.pullRequest.body.contains(tmp.path))
        #expect(!draft.pullRequest.body.contains("Tính tổng"))
        #expect(store.desktop?.draft == draft)
        await #expect(throws: (any Error).self) { try await client.shipDraft(numericID, digest: try #require(ship.testedDigest)) }
        try await git("branch", branch)
        #expect(try await client.gitStatus(numericID).state == "branch_exists")
        try await git("branch", "-D", branch)
        try await git("config", "commit.gpgSign", "true")
        #expect(try await client.gitStatus(numericID).state == "signing_required")
        try await git("config", "--unset", "commit.gpgSign")
        // A refresh on request reads Git again even though Core has no new events.
        try Data("// UNRELATED".utf8).write(to: project.appendingPathComponent("notes.txt"))
        try await git("add", "notes.txt")
        try await git("commit", "-q", "--no-gpg-sign", "-m", "unrelated")
        try await desktop.refreshGit()
        if let event = await stream.next() { store.apply(event) }
        #expect(store.desktop?.git?.state == "ready" && store.desktop?.git?.head != gitReady.head)
        let marker = project.appendingPathComponent(".git")
        let parked = tmp.appendingPathComponent("parked-git")
        try fm.moveItem(at: marker, to: parked)
        let plain = try await client.gitStatus(numericID)
        #expect(plain.state == "not_repository" && !plain.canCommit)
        #expect(try await client.ship(numericID).canExport)
        try fm.moveItem(at: parked, to: marker)
        // P4: local receipts only. No attempt has been made, and a restart keeps the same answer.
        #expect(client.health.supports("v1.github_status"))
        let receipts = try await client.githubStatus(numericID)
        #expect(receipts.pr == nil && receipts.release == nil)
        #expect(store.desktop?.github == receipts)
        // P5: cached tracking only; nothing was refreshed for these runs.
        #expect(client.health.supports("v1.github_tracking"))
        let tracked = try await client.githubTracking(numericID)
        #expect(tracked.pr == nil && tracked.release == nil && store.desktop?.tracking == tracked)
        #expect(try await client.githubTracking(start.id).belongs(to: start.id))
        await #expect(throws: (any Error).self) { try await client.githubTracking(999) }
        #expect(try await reconnect.githubStatus(start.id).belongs(to: start.id))
        await #expect(throws: (any Error).self) { try await client.githubStatus(999) }
        let attached = try RustSession(client: reconnect, project: project, preset: "Team", team: roster, runID: numericID)
        try await attached.refresh()
        var replay = attached.events.makeAsyncIterator()
        if let event = await replay.next(), case .desktop(let state, _) = event.payload {
            #expect(state == store.desktop)
        } else { Issue.record("Missing restored desktop state") }
        let demo = try CoreIPC.Job(key: "swift-2", project: project, goal: "Offline", team: [
            team[0], CoreIPC.Agent(name: "Worker", role: .worker, provider: .claude), team[3]
        ], mode: .rehearse)
        let other = try await reconnect.start(demo)
        #expect(try await reconnect.control(.pause, runID: other.id).status == "paused")
        let paused = try await reconnect.snapshot(other.id)
        #expect(paused.graph == nil && paused.run.mode == .rehearse)
        #expect(try await reconnect.control(.resume, runID: other.id).status == "running")
        #expect(try await reconnect.control(.cancel, runID: other.id).status == "cancelling")
        let prefix = try await reconnect.events(after: .init(runID: other.id), through: paused)
        #expect(prefix.last?.kind == "paused")
        await #expect(throws: IPCError.self) { try await client.snapshot(999) }
        #expect(try String(contentsOf: project.appendingPathComponent("a.js"), encoding: .utf8) == "// BASE_A")
        // A changed source invalidates the preview: export refuses and the window drops the candidate.
        try Data("// CHANGED_B".utf8).write(to: project.appendingPathComponent("b.js"))
        var refused = false
        do { _ = try await desktop.acceptedPatch(runID: runID) } catch { refused = true }
        try #require(refused, "Core exported a patch after its source changed")
        #expect(try await client.ship(numericID).state == "stale")
        let staleGit = try await client.gitStatus(numericID)
        #expect(staleGit.state == "stale" && !staleGit.canCommit && staleGit.command == nil)
        await #expect(throws: (any Error).self) { try await client.shipDraft(numericID, digest: try #require(ship.digest)) }
        var stale = store
        while let event = await stream.next() {
            stale.apply(event)
            if stale.desktop?.candidate == nil { break }
        }
        #expect(stale.desktop?.candidate == nil && stale.desktop?.problem != nil)
        #expect(try String(contentsOf: project.appendingPathComponent("b.js"), encoding: .utf8) == "// CHANGED_B")
        // Offline restart: receipts, Ship and Git answers come back from local state alone.
        let receiptsBefore = try await client.githubStatus(numericID)
        let trackingBefore = try await client.githubTracking(numericID)
        #expect(await process.stop())
        let restarted = Process()
        restarted.executableURL = process.executableURL
        restarted.arguments = process.arguments
        restarted.environment = process.environment
        try restarted.run()
        defer { await restarted.stop() }
        var revived: RustCoreClient?
        for _ in 0..<100 where revived == nil {
            revived = try? await RustCoreClient.connect(home: home)
            if revived == nil { try await Task.sleep(for: .milliseconds(40)) }
        }
        let back = try #require(revived)
        #expect(back.health.supports("v1.github_status") && back.health.supports("v1.git_status"))
        #expect(try await back.githubStatus(numericID) == receiptsBefore)
        #expect(try await back.githubTracking(numericID) == trackingBefore)
        #expect(try await back.ship(numericID).state == "stale")
        #expect(try await back.gitStatus(numericID).command == nil)
        let reopened = try RustSession(client: back, project: project, preset: "Team", team: roster, runID: numericID)
        try await reopened.refresh()
        var reopenedEvents = reopened.events.makeAsyncIterator()
        if let event = await reopenedEvents.next(), case .desktop(let state, _) = event.payload {
            #expect(state.github == receiptsBefore && state.tracking == trackingBefore && state.ship?.state == "stale" && state.draft == nil)
        } else { Issue.record("Missing desktop state after restart") }
    }
}
