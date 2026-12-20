import Darwin
import Foundation
import Testing
@testable import OmniCore

/// Lead P3: real Core contract tests for design review, local edit bounds, competing decisions,
/// preset drift during recommendation, shared files, skill pins, execution policy, and privacy.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustDesignReviewTests {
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

    private func waitForLaunches(_ f: P15Fixture, provider: String, atLeast count: Int,
                                 timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if f.launches(provider) >= count { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(f.launches(provider) >= count)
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

    /// Decode and verify all 14 wire pairs from `native/tests/lead/design-team.json`.
    @Test func decodesAllFourteenDesignTeamSamplePairs() throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let file = root.appendingPathComponent("tests/lead/design-team.json")
        let pairs = try JSONDecoder().decode([SamplePair].self, from: Data(contentsOf: file))
        #expect(pairs.count == 14)

        var checked = 0
        for pair in pairs {
            if let error = pair.response.error {
                #expect(error.code == -32000 && !error.message.isEmpty)
                checked += 1
                continue
            }
            switch pair.request.method {
            case "v1.design_propose", "v1.design_edit", "v1.design_decide", "v1.team_propose", "v1.team_route":
                let receipt = try decodeResult(pair.response.result, as: CoreIPC.DiscoveryReceipt.self)
                #expect(receipt.thread == 1 && receipt.version >= 3)
            case "v1.discovery_read":
                let snap = try decodeResult(pair.response.result, as: CoreIPC.DiscoverySnapshot.self)
                #expect(snap.thread == 1 && snap.project == "/fixture/project")
                switch pair.case {
                case "draft":
                    #expect(!snap.approved && snap.design?.goal == "sum" && snap.entries.first?.designOutput != nil)
                case "edited":
                    #expect(!snap.approved && snap.design?.goal == "Sum" && snap.design?.acceptance == "Sum is three")
                case "selected":
                    #expect(snap.approved && snap.assembly?.preset == "Pool" && snap.assembly?.team.count == 4)
                    #expect(snap.assembly?.workerQuestions == nil && snap.assembly?.executionPolicy == nil)
                    #expect(snap.entries.first?.assemblyOutput?.digest == snap.assembly?.digest)
                case "review":
                    #expect(snap.approved && snap.assembly?.workerQuestions == true)
                    #expect(snap.assembly?.executionPolicy?.maxParallel == 2)
                    #expect(snap.assembly?.executionPolicy?.workerContext == .task)
                default:
                    break
                }
            case "v1.provider_registry":
                let result = try #require(pair.response.result)
                #expect(result["preset"]?.string == "Pool" && result["lead_matches"]?.bool == true)
                #expect(result["provider_tools"]?.bool == false)
            case "v1.design_start_plan":
                let started = try decodeResult(pair.response.result, as: CoreIPC.Started.self)
                #expect(started.id == 1)
                if pair.case == "plan" { #expect(!started.replayed) }
                if pair.case == "replay-plan" { #expect(started.replayed) }
            default:
                Issue.record("Unexpected design-team sample method \(pair.request.method)")
            }
            checked += 1
        }
        #expect(checked == 14)
    }

    /// Unfinished chat, unanswered questions, and stale revisions cannot enter design review.
    @Test @MainActor func gatesRequireSettledChatAndAnsweredQuestions() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        #expect(client.supportsTeamAssembly)
        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let opened = try #require(await session.openThread(provider: .codex))
        #expect(opened.version == 0 && !session.canProposeOrEditDesign)

        // Unfinished chat (version 0): Core refuses design_propose, design_edit and design_decide.
        await #expect(throws: Error.self) {
            _ = try await client.designPropose(thread: opened.thread, version: 0, key: "premature")
        }
        await #expect(throws: Error.self) {
            _ = try await client.designEdit(thread: opened.thread, version: 0, key: "premature-edit",
                                            design: CoreIPC.DesignProposal(goal: "g", approach: "a", acceptance: "c"))
        }

        // Open question group blocks design review until answered.
        #expect(await session.sendText("ask-choices"))
        let asked = try await session.waitUntilSettled()
        #expect(asked.version == 1 && asked.hasPendingQuestions && !session.canProposeOrEditDesign)
        await #expect(throws: Error.self) {
            _ = try await client.designPropose(thread: opened.thread, version: 1, key: "unanswered")
        }
        #expect(!(await session.proposeDesign()))

        // Answering unlocks design review; stale version 1 is rejected.
        session.questionDraft.selected["methods"] = ["email"]
        #expect(await session.sendAnswers())
        let ready = try await session.waitUntilSettled()
        #expect(ready.version == 2 && !ready.hasPendingQuestions && session.canProposeOrEditDesign)
        await #expect(throws: Error.self) {
            _ = try await client.designPropose(thread: opened.thread, version: 1, key: "stale-v")
        }
        #expect(try await client.history().isEmpty)
        await f.stop()
    }

    /// 8,192 vs 8,193 byte composed goal bound, rejection + recreate requiring fresh decision,
    /// late generated proposal cancellation/replacement, and second-window competing decision.
    @Test @MainActor func localEditBoundsRejectionReplacementAndCompetingWindowDecision() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let opened = try #require(await session.openThread(provider: .codex))
        let thread = opened.thread

        #expect(await session.sendText("Need private discovery phrase kept private"))
        _ = try await session.waitUntilSettled()
        #expect(f.launches(".codex") == 1)

        // Generate initial draft via Lead.
        #expect(await session.proposeDesign())
        let drafted = try await session.waitUntilSettled()
        let draftDesign = try #require(drafted.design)
        #expect(drafted.version == 2 && !drafted.approved && f.launches(".codex") == 2)

        // 8,193-byte composed goal rejected by Core without spending key or advancing version.
        let overhead = "\n\nThiết kế\n\n\nTiêu chí nghiệm thu\n".utf8.count + 2
        let exact = CoreIPC.DesignProposal(
            goal: "g",
            approach: String(repeating: "a", count: CoreIPC.maxDiscoveryTextBytes - overhead),
            acceptance: "c"
        )
        let over = CoreIPC.DesignProposal(
            goal: "g",
            approach: String(repeating: "a", count: CoreIPC.maxDiscoveryTextBytes - overhead + 1),
            acceptance: "c"
        )
        #expect(exact.sharedGoalBytes == 8192 && over.sharedGoalBytes == 8193)

        var rejectedMessage = ""
        do {
            _ = try await client.designEdit(thread: thread, version: 2, key: "size-key", design: over)
            Issue.record("Expected Core to reject 8193-byte composed goal")
        } catch IPCError.remote(_, let message) {
            rejectedMessage = message
        }
        #expect(rejectedMessage.contains("8192"))
        // Key was not spent and version stayed at 2; exact 8,192 bytes succeeds with the same key.
        let editReceipt = try await client.designEdit(thread: thread, version: 2, key: "size-key", design: exact)
        #expect(editReceipt.version == 3 && !editReceipt.replayed)
        let editedSnap = try await settled(client, thread: thread)
        let editedDigest = try #require(editedSnap.design?.digest)
        #expect(editedDigest != draftDesign.digest)

        // Old draft digest is rejected; rejecting the edited design preserves history and clears approval.
        await #expect(throws: Error.self) {
            _ = try await client.designDecide(thread: thread, version: 3, key: "stale-d",
                                              digest: draftDesign.digest, decision: .approve)
        }
        _ = try await client.designDecide(thread: thread, version: 3, key: "reject-1",
                                          digest: editedDigest, decision: .reject)
        let rejectedSnap = try await settled(client, thread: thread)
        #expect(rejectedSnap.version == 4 && !rejectedSnap.approved && rejectedSnap.design == nil)

        // Recreating the rejected design with IDENTICAL text yields a new digest and requires a fresh decision.
        _ = try await client.designEdit(thread: thread, version: 4, key: "recreate", design: exact)
        let recreated = try await settled(client, thread: thread)
        let recreatedDigest = try #require(recreated.design?.digest)
        #expect(recreated.version == 5 && !recreated.approved && recreatedDigest != editedDigest)
        await #expect(throws: Error.self) {
            _ = try await client.designDecide(thread: thread, version: 5, key: "use-old",
                                              digest: editedDigest, decision: .approve)
        }

        // Replacement during a draft: set approach to `slow-discovery`, start `design_propose`,
        // wait for Codex double to launch, cancel and settle before editing again.
        _ = try await client.designEdit(
            thread: thread, version: 5, key: "set-slow",
            design: CoreIPC.DesignProposal(goal: "Sum", approach: "slow-discovery", acceptance: "Sum is three")
        )
        _ = try await settled(client, thread: thread) // version 6
        let launchesBeforeSlow = f.launches(".codex")
        let slowProposal = try await client.designPropose(thread: thread, version: 6, key: "slow-propose")
        #expect(slowProposal.version == 7 && !slowProposal.replayed)
        try await waitForLaunches(f, provider: ".codex", atLeast: launchesBeforeSlow + 1)
        let pendingSnap = try await client.discoveryRead(thread: thread, limit: 10)
        #expect(pendingSnap.pending && pendingSnap.design == nil)
        _ = try await client.discoveryCancel(thread: thread, version: 7)
        let cancelledSnap = try await settled(client, thread: thread)
        #expect(cancelledSnap.version == 7 && !cancelledSnap.pending && cancelledSnap.entries.last?.state == "cancelled")

        // Edit cleanly after cancel (version 8). Replaying old proposal recovers receipt only.
        _ = try await client.designEdit(
            thread: thread, version: 7, key: "clean-after-cancel",
            design: CoreIPC.DesignProposal(goal: "Sum", approach: "Two modules", acceptance: "Sum is three")
        )
        let cleanSnap = try await settled(client, thread: thread)
        let cleanDigest = try #require(cleanSnap.design?.digest)
        #expect(cleanSnap.version == 8 && !cleanSnap.approved)
        let replayedSlow = try await client.designPropose(thread: thread, version: 6, key: "slow-propose")
        #expect(replayedSlow.replayed && replayedSlow.version == 7)
        #expect((try await settled(client, thread: thread)).version == 8)

        // Second-window competing design decision: only one decision wins, stale window refreshes.
        let window1 = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let window2 = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        await window1.selectThread(thread)
        await window2.selectThread(thread)
        #expect(window1.snapshot?.version == 8 && window2.snapshot?.version == 8)
        let approveOK = await window1.decideDesign(digest: cleanDigest, decision: .approve, key: "win-1")
        let rejectOK = await window2.decideDesign(digest: cleanDigest, decision: .reject, key: "win-2")
        #expect(approveOK && !rejectOK)
        #expect(window1.snapshot?.approved == true && window1.snapshot?.version == 9)
        #expect(window2.snapshot?.approved == true && window2.snapshot?.version == 9)
        #expect(window2.problem != nil)

        // Historical decisions preserved in chronological entries (including earlier rejection at v4 and approval at v9).
        let history = try await client.discoveryRead(thread: thread, limit: 10)
        let decisions = history.entries.compactMap(\.designDecision)
        #expect(decisions == [.reject, .approve])
        #expect(try await client.history().isEmpty)
        await f.stop()
    }

    /// Preset drift during recommendation, duplicate/unknown workers, incompatible Lead model,
    /// shared files requiring both owners, reviewer read scope, skill pins, execution policy and privacy.
    @Test @MainActor func teamProposalPresetDriftSharedFilesSkillPinsAndPolicy() async throws {
        let f = try P15Fixture()
        let client = try await f.launch()
        let project = try canonical(f.project)

        let session = DiscoverySession(client: client, project: project, pollInterval: .milliseconds(40))
        let opened = try #require(await session.openThread(provider: .codex))
        let thread = opened.thread

        #expect(await session.sendText("Keep private discovery phrase out of the run"))
        _ = try await session.waitUntilSettled()
        #expect(await session.editDesign(CoreIPC.DesignProposal(
            goal: "Sum", approach: "Two modules", acceptance: "Sum is three"
        )))
        let edited = try #require(session.snapshot)
        let designDigest = try #require(edited.design?.digest)
        #expect(await session.decideDesign(digest: designDigest, decision: .approve))
        #expect(session.snapshot?.approved == true && session.snapshot?.assembly == nil)
        let launchesAfterApprove = f.launches(".codex")

        // 1. Preset change during Lead recommendation (`slow-discovery` on Backend model).
        var slowTeam = f.team
        try f.seedCatalog("claude", models: ["slow-discovery", "claude-sonnet-4-6"])
        slowTeam[1].model = "slow-discovery"
        try await client.saveTeam("Pool", team: slowTeam)

        #expect(await session.proposeTeam(preset: "Pool", test: "test.js", workers: nil, key: "rec-slow"))
        try await waitForLaunches(f, provider: ".codex", atLeast: launchesAfterApprove + 1)

        // Save a different model while recommendation is pending.
        var updatedTeam = f.team
        updatedTeam[1].model = "claude-sonnet-4-6"
        try await client.saveTeam("Pool", team: updatedTeam)

        let afterDrift = try await session.waitUntilSettled()
        #expect(afterDrift.approved && afterDrift.design != nil && afterDrift.assembly == nil && afterDrift.runId == nil)
        #expect(afterDrift.entries.last?.state == "failed" && afterDrift.entries.last?.failureReason == "invalid_proposal")
        let launchesAfterDrift = f.launches(".codex")

        // 2. Duplicate workers, unknown workers, incompatible Lead model rejected without extra CLI calls.
        let v = afterDrift.version
        await #expect(throws: Error.self) {
            _ = try await client.teamPropose(thread: thread, version: v, key: "dup",
                                             preset: "Pool", test: "test.js", workers: ["Backend", "Backend"])
        }
        await #expect(throws: Error.self) {
            _ = try await client.teamPropose(thread: thread, version: v, key: "unk",
                                             preset: "Pool", test: "test.js", workers: ["MissingWorker"])
        }
        var mismatchedLead = f.team
        mismatchedLead[0].provider = .claude
        try await client.saveTeam("WrongLead", team: mismatchedLead)
        await #expect(throws: Error.self) {
            _ = try await client.teamPropose(thread: thread, version: v, key: "wrong-lead",
                                             preset: "WrongLead", test: "test.js", workers: ["Backend"])
        }

        // 3. Overlapping edits rejected on preset save; shared file requires both named owners;
        //    reviewer read scope and pinned skills preserved; changed pin blocks design_start_plan.
        var overlapping = f.team
        overlapping[2].editFiles = ["a.js"]
        await #expect(throws: Error.self) {
            try await client.saveTeam("Overlap", team: overlapping)
        }

        var sharedTeam = f.team
        sharedTeam[2].editFiles = ["a.js"]
        sharedTeam[1].sharedFiles = ["a.js"]
        sharedTeam[2].sharedFiles = ["a.js"]
        sharedTeam[3].permission = .read
        sharedTeam[3].scope = "test.js"
        sharedTeam[1].skills = ["api"]
        sharedTeam[1].skillPins = ["api": String(repeating: "a", count: 64)]
        try await client.saveTeam("Pool", team: sharedTeam)

        // Selecting only one owner of shared file `a.js` is rejected.
        await #expect(throws: Error.self) {
            _ = try await client.teamPropose(thread: thread, version: v, key: "one-owner",
                                             preset: "Pool", test: "test.js", workers: ["Backend"])
        }

        // Selecting both owners locally with opted-in worktree execution policy succeeds with 0 extra Lead calls.
        let policy = CoreIPC.ExecutionPolicy(maxParallel: 2, workerContext: .task, workspace: .gitWorktree)
        #expect(await session.proposeTeam(
            preset: "Pool", test: "test.js", workers: ["Frontend", "Backend"],
            workerQuestions: false, executionPolicy: policy, key: "explicit-both"
        ))
        let previewSnap = try #require(session.snapshot)
        let assembly = try #require(previewSnap.assembly)
        #expect(f.launches(".codex") == launchesAfterDrift)
        #expect(assembly.preset == "Pool" && assembly.test == "test.js")
        #expect(assembly.workerQuestions == nil || assembly.workerQuestions == false)
        #expect(assembly.executionPolicy?.maxParallel == 2)
        #expect(assembly.executionPolicy?.workerContext == .task)
        #expect(assembly.executionPolicy?.workspace == .gitWorktree)
        #expect(assembly.team.first(where: { $0.role == .reviewer })?.permission == .read)
        #expect(assembly.team.first(where: { $0.role == .reviewer })?.scope == "test.js")
        #expect(assembly.team.first(where: { $0.name == "Backend" })?.skillPins?["api"] == String(repeating: "a", count: 64))
        // Private discovery phrase must not leak into shared goal or assembly reason.
        #expect(!assembly.goal.contains("private discovery phrase"))
        #expect(!assembly.reason.contains("private discovery phrase"))

        // Changing a skill pin on the saved preset blocks `design_start_plan` even though worker names match.
        sharedTeam[1].skillPins = ["api": String(repeating: "b", count: 64)]
        try await client.saveTeam("Pool", team: sharedTeam)
        await #expect(throws: Error.self) {
            _ = try await client.designStartPlan(
                thread: thread, version: previewSnap.version, key: "blocked-by-pin", digest: assembly.digest
            )
        }
        // Stale design digest also rejected by `design_start_plan`.
        await #expect(throws: Error.self) {
            _ = try await client.designStartPlan(
                thread: thread, version: previewSnap.version, key: "wrong-digest", digest: designDigest
            )
        }
        #expect(f.launches(".codex") == launchesAfterDrift)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await client.history().isEmpty)
        await f.stop()
    }
}
