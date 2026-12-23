import Darwin
import Foundation
import OmniCore
import SwiftUI
import Testing
@testable import OmniUI

/// Lead P3 window tests against real disposable Rust Core and P15 CLI doubles.
/// Exercises competing window plan starts, dropped start reply + manual receipt recovery,
/// zero workers before `v1.approve_plan` on the displayed plan version, late second approval
/// rejection, no candidate acceptance by design actions, private text concealment, and New Run.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustTeamWindowTests {
    @Test func raceStartsDropReceiptReconnectAndApproveDisplayedPlanVersionOnce() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()

        // Relay drops the first `v1.design_start_plan` reply AFTER Core creates and links the run.
        let relay = try TeamDropOnceRelay(upstream: f.state.appendingPathComponent("core.sock"),
                                          dropMethod: "v1.design_start_plan")
        defer { relay.stop() }

        let window1 = try await RustWindow.open(f.project, home: relay.home)
        let window2 = try await RustWindow.open(f.project, home: f.state)
        let d1 = try #require(window1.workspace.discovery)
        let d2 = try #require(window2.workspace.discovery)
        #expect(window1.workspace.supportsDesignReview && window1.workspace.supportsTeamAssembly)

        // Save preset and run discovery -> edit -> approve -> explicit preview with execution policy.
        try await direct.saveTeam("Pool", team: f.team)
        await window1.workspace.reload()

        let opened = try #require(await d1.openThread(provider: .codex))
        let thread = opened.thread
        #expect(await d1.sendText("Keep private discovery phrase out of the run and logs"))
        _ = try await d1.waitUntilSettled()

        #expect(await d1.editDesign(CoreIPC.DesignProposal(
            goal: "Sum", approach: "Two modules", acceptance: "Sum is three"
        )))
        let designDigest = try #require(d1.snapshot?.design?.digest)
        #expect(await d1.decideDesign(digest: designDigest, decision: .approve))
        #expect(d1.snapshot?.approved == true && d1.snapshot?.assembly == nil)

        let policy = CoreIPC.ExecutionPolicy(maxParallel: 2, workerContext: .task)
        #expect(await d1.proposeTeam(
            preset: "Pool", test: "test.js", workers: ["Frontend", "Backend"],
            workerQuestions: false, executionPolicy: policy, key: "p3-preview"
        ))
        let previewSnap = try #require(d1.snapshot)
        let assembly = try #require(previewSnap.assembly)
        let startVersion = previewSnap.version

        // Sync window 2 onto the exact same thread and assembly before racing plan start.
        await d2.selectThread(thread)
        #expect(d2.snapshot?.assembly?.digest == assembly.digest && d2.snapshot?.version == startVersion)

        // Window 1 calls `design_start_plan` through the relay: Core accepts and links one run,
        // then the relay drops the reply frame. Window 1 retains the exact uncertain start key.
        let dropped = await window1.workspace.startDiscoveryPlan(assemblyDigest: assembly.digest, key: "plan-win-1")
        #expect(dropped == nil)
        let uncertain = try #require(d1.outstanding)
        #expect(uncertain.key == "plan-win-1" && uncertain.version == startVersion)
        #expect(uncertain.payload == .designStartPlan(digest: assembly.digest))
        #expect(uncertain.problem != nil)

        // Competing window 2 attempts to start with a different key at the same version: rejected!
        let competing = await window2.workspace.startDiscoveryPlan(assemblyDigest: assembly.digest, key: "plan-win-2")
        #expect(competing == nil)
        #expect(d2.problem != nil)

        // Reconnect window 1 directly to Core and explicitly recover the lost start receipt.
        #expect(await window1.workspace.reconnectDiscovery(home: f.state))
        #expect(d1.outstanding?.key == "plan-win-1")
        let recoveredID = try #require(await window1.workspace.retryDiscoveryStartPlan())
        #expect(d1.outstanding == nil)
        // Discovery thread selection stays retained on the same thread after attaching the run.
        #expect(d1.threadID == thread && d1.snapshot?.runId == recoveredID)
        #expect(d1.snapshot?.runs?.count == 1 && d1.snapshot?.runs?.first?.id == recoveredID)

        // Reopen the same run in window 2; exactly one run exists in Core history.
        await window2.workspace.open(run: recoveredID)
        #expect(try await direct.history().count == 1)

        // Wait for the plan gate. Workers MUST stay at zero launches before `v1.approve_plan`.
        let planGate = try await f.waitGate(direct, runID: recoveredID, kind: "plan")
        let planVersion = planGate.version
        #expect(planGate.executionPolicy?.maxParallel == 2)
        #expect(planGate.executionPolicy?.workerContext == .task)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)

        // Sync window 1 onto the plan gate and confirm PlanInspector has policy & waves.
        await window1.workspace.open(run: recoveredID)
        let displayedPlan = try #require(window1.model.desktop?.plan)
        #expect(displayedPlan.version == planVersion)
        #expect(displayedPlan.executionPolicy?.maxParallel == 2)
        #expect(!displayedPlan.waves.isEmpty)

        // Wrong version (thread version instead of plan version) is rejected by Core.
        let threadVersion = Int(d1.snapshot?.version ?? 0)
        if threadVersion != planVersion {
            await #expect(throws: Error.self) {
                _ = try await direct.approvePlan(recoveredID, version: threadVersion)
            }
        }
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)

        // Approve the displayed plan version once; a late second approval is rejected.
        await window1.model.approvePlan(version: planVersion)
        await #expect(throws: Error.self) {
            _ = try await direct.approvePlan(recoveredID, version: planVersion)
        }

        // Wait for execution to pause at candidate review (`awaiting_human`): no design action
        // accepts the candidate and project files remain untouched on disk.
        let awaiting = try await f.waitStatus(direct, runID: recoveredID, status: "awaiting_human")
        #expect(awaiting.run.status == "awaiting_human" && awaiting.graph != nil)
        #expect(f.launches(".claude") > 0)
        #expect(!awaiting.run.goal.contains("private discovery phrase"))
        #expect(try String(contentsOf: f.project.appendingPathComponent("a.js"), encoding: .utf8) == "// BASE_A")
        #expect(try String(contentsOf: f.project.appendingPathComponent("b.js"), encoding: .utf8) == "// BASE_B")

        // Private discussion text must never appear in Activity logs or run events.
        await window1.workspace.open(run: recoveredID)
        #expect(!window1.model.store.log.contains {
            $0.text.contains("private discovery phrase") || ($0.raw?.contains("private discovery phrase") ?? false)
        })

        // Replaying the original `design_start_plan` key returns the same run ID without accepting candidate.
        let replayedStart = try await direct.designStartPlan(
            thread: thread, version: startVersion, key: "plan-win-1", digest: assembly.digest
        )
        #expect(replayedStart.id == recoveredID && replayedStart.replayed)
        #expect(try await direct.snapshot(recoveredID).run.status == "awaiting_human")
        await f.stop()
    }

    /// The one-card hand-over: one press saves the edit, approves it, reviews the team and starts the plan.
    @Test func oneHandoverReachesThePlanGateWithTheEditedGoal() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let window = try await RustWindow.open(f.project, home: f.state)
        let discovery = try #require(window.workspace.discovery)
        _ = try #require(await discovery.openThread(provider: .codex))
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()

        var design = CoreIPC.DesignProposal(from: try #require(discovery.snapshot?.design))
        design.acceptance = "Sum is three, checked by hand"
        let team = try #require(await window.workspace.team(named: "Pool"))
        let order = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: team, workers: ["Backend", "Frontend"], test: "test.js")
        let runID = try #require(await window.workspace.handOver(order))
        #expect(discovery.snapshot?.runId == runID && !discovery.isHandingOver)
        #expect(RunDefaults.load(project: window.workspace.canonicalProject)
            == RunDefaults(preset: "Pool", mode: .coordinate, test: "test.js"))

        // The plan still waits for the person, and no worker has run.
        _ = try await f.waitGate(direct, runID: runID, kind: "plan")
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        #expect(try await direct.run(runID).goal.contains("checked by hand"))
        // Pressing again cannot start a second run.
        #expect(await window.workspace.handOver(order) == nil)
        #expect(try await direct.history().count == 1)
        await window.model.controlRun(.cancel)
        _ = try await f.waitStatus(direct, runID: runID, status: "cancelled")

        // "Sửa và giao lại" hands over the same text on purpose, for example with another team.
        let second = try #require(await window.workspace.handOver(order, again: true))
        #expect(second != runID && discovery.snapshot?.runId == second)
        _ = try await f.waitGate(direct, runID: second, kind: "plan")
        await window.model.controlRun(.cancel)
        await f.stop()
    }

    @Test func aTeamThatDiffersFromTheCardStopsTheHandoverAndItResumes() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let window = try await RustWindow.open(f.project, home: f.state)
        let discovery = try #require(window.workspace.discovery)
        _ = try #require(await discovery.openThread(provider: .codex))
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()
        let design = CoreIPC.DesignProposal(from: try #require(discovery.snapshot?.design))
        let shown = try #require(await window.workspace.team(named: "Pool"))

        // Someone changes a worker after the card was drawn.
        var changed = f.team
        changed[1].instructions = "Rewrite everything"
        try await direct.saveTeam("Pool", team: changed)
        let stale = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: shown, workers: ["Backend", "Frontend"], test: "test.js")
        #expect(await window.workspace.handOver(stale) == nil)
        #expect(discovery.problem?.contains("đội trên Core đã khác") == true && !discovery.isHandingOver)
        #expect(try await direct.history().isEmpty)

        // With the current team on the card, the saved approval is used and only the team is reviewed again.
        let current = try #require(await window.workspace.team(named: "Pool"))
        let order = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: current, workers: ["Backend", "Frontend"], test: "test.js")
        let runID = try #require(await window.workspace.handOver(order))
        #expect(discovery.entries.filter { $0.op == "design_decide" }.count == 1)
        _ = try await f.waitGate(direct, runID: runID, kind: "plan")
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)
        await window.model.controlRun(.cancel)
        await f.stop()
    }

    /// B1a: the profile on the card is the one Core reviews, runs with and shows at the plan gate.
    @Test func theCardsProfileReachesThePlanGate() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let window = try await RustWindow.open(f.project, home: f.state)
        guard !direct.workerSupport.autonomy.isEmpty else {
            #expect(window.workspace.startingAutonomy == nil)
            await f.stop()
            return
        }
        await window.workspace.reload()
        #expect(window.workspace.startingAutonomy == .balanced)
        let discovery = try #require(window.workspace.discovery)
        _ = try #require(await discovery.openThread(provider: .codex))
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()

        // Reviewed without a profile, as before the update.
        let design = try #require(discovery.snapshot?.design)
        #expect(await discovery.decideDesign(digest: design.digest, decision: .approve))
        #expect(await discovery.proposeTeam(preset: "Pool", test: "test.js", workers: ["Backend", "Frontend"]))
        _ = try await discovery.waitUntilSettled()
        let form = HandoverForm()
        await form.load(window.workspace, snapshot: try #require(discovery.snapshot))
        form.showDesign(discovery.snapshot?.design)
        #expect(form.autonomy == .balanced && form.executionPolicy == nil)
        #expect(form.workers == ["Backend", "Frontend"] && form.test == "test.js")

        let runID = try #require(await window.workspace.handOver(form.order))
        let gate = try await f.waitGate(direct, runID: runID, kind: "plan")
        #expect(gate.executionPolicy?.autonomy == .balanced)
        #expect(try await direct.run(runID).executionPolicy?.autonomy == .balanced)
        // The project is no longer new, and still starts balanced.
        await window.workspace.loadHistory(reset: true)
        #expect(window.workspace.startingAutonomy == .balanced)
        await window.model.controlRun(.cancel)
        await f.stop()
    }

    /// S4: from the hand-over to the accepted result without leaving the conversation.
    @Test func aRunIsPlannedDecidedAndAcceptedInItsConversation() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let window = try await RustWindow.open(f.project, home: f.state)
        let workspace = window.workspace, model = window.model
        let discovery = try #require(workspace.discovery)
        let thread = try #require(await discovery.openThread(provider: .codex)).thread
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()
        let design = CoreIPC.DesignProposal(from: try #require(discovery.snapshot?.design))
        let team = try #require(await workspace.team(named: "Pool"))
        let order = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: team, workers: ["Backend", "Frontend"], test: "test.js")
        let run = try #require(await workspace.handOver(order))

        // The conversation stays where it is and holds the run, under the step that started it.
        #expect(place(window, from: .thread(thread)) == .thread(thread))
        await workspace.showRun(of: try #require(discovery.snapshot))
        #expect(workspace.thread(of: run) == thread)
        #expect(discovery.talk.first { $0.version == RunPlace.anchor(of: run, in: discovery.talk, runs: discovery.snapshot?.runs) }?.op == "design_start_plan")

        _ = try await f.waitGate(direct, runID: run, kind: "plan")
        try await window.core.refresh()
        #expect(await shows(.plan, in: model) && model.canApprovePlan)
        #expect(cardWidth(window) <= DiscoveryLayoutTests.narrowCard)
        #expect(f.launches(".claude") + f.launches(".gemini") == 0)

        // The next launch opens the unfinished run in this conversation.
        let again = try await RustWindow.open(f.project, home: f.state)
        #expect(await shows(.plan, in: again.model))
        #expect(place(again, from: .newChat) == .thread(thread))

        await model.approvePlan(version: try #require(model.desktop?.plan?.version))
        _ = try await f.waitStatus(direct, runID: run, status: "awaiting_human")
        try await window.core.refresh()
        for _ in 0..<100 where model.desktop?.candidate == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(RunMoment(model) == .result)
        let candidate = try #require(model.desktop?.candidate)
        #expect(Set(candidate.files.map(\.path)) == ["a.js", "b.js"])
        #expect(cardWidth(window) <= DiscoveryLayoutTests.narrowCard)

        await model.decideCandidate(digest: candidate.reviewedDigest, accept: true)
        try await window.core.refresh()
        #expect(await shows(.accepted, in: model))
        #expect(model.desktop?.approvedPlan == model.desktop?.plan?.version)
        // Accepting picks the result. It writes nothing in the project.
        #expect(try String(contentsOf: f.project.appendingPathComponent("a.js"), encoding: .utf8) == "// BASE_A")
        await f.stop()
    }

    /// U2: a run nobody looks at calls for each decision once, whichever run the window shows.
    @Test func anUnwatchedRunCallsForItsDecisions() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let window = try await RustWindow.open(f.project, home: f.state)
        let workspace = window.workspace
        await workspace.reload()
        let watch = RunWatch()
        func read() async -> [RunCall] {
            await workspace.refreshHistory()
            return await watch.read(workspace.history, project: workspace.canonicalProject, client: workspace.client)
        }
        #expect(await read().isEmpty)

        let discovery = try #require(workspace.discovery)
        _ = try #require(await discovery.openThread(provider: .codex))
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()
        let design = CoreIPC.DesignProposal(from: try #require(discovery.snapshot?.design))
        let team = try #require(await workspace.team(named: "Pool"))
        let order = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: team, workers: ["Backend", "Frontend"], test: "test.js")
        let run = try #require(await workspace.handOver(order))
        _ = try await f.waitGate(direct, runID: run, kind: "plan")
        let plan = await read()
        #expect(plan.map(\.kind) == [.plan] && plan.map(\.run) == [run])
        #expect(await read() == plan)

        try await window.core.refresh()
        #expect(await shows(.plan, in: window.model))
        await window.model.approvePlan(version: try #require(window.model.desktop?.plan?.version))
        _ = try await f.waitStatus(direct, runID: run, status: "awaiting_human")
        #expect(await read().map(\.kind) == [.result])

        // A window opened later finds the result without announcing it again.
        let late = await RunWatch().read(workspace.history, project: workspace.canonicalProject, client: workspace.client)
        #expect(late.map(\.kind) == [.result] && late.allSatisfy { $0.isQuiet })

        try await window.core.refresh()
        for _ in 0..<100 where window.model.desktop?.candidate == nil { try await Task.sleep(for: .milliseconds(50)) }
        await window.model.decideCandidate(digest: try #require(window.model.desktop?.candidate?.reviewedDigest), accept: true)
        #expect(await read().isEmpty)
        await f.stop()
    }

    /// U2: closing the window does not lose the run, and its notice opens the project again.
    @Test func aRunStillCallsAfterItsWindowCloses() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let desk = FakeDesk(), center = RunCallCenter(desk: desk, every: .milliseconds(100))
        let window = try await RustWindow.open(f.project, home: f.state)
        let workspace = window.workspace
        workspace.callCenter = center
        center.opened(workspace)
        let discovery = try #require(workspace.discovery)
        _ = try #require(await discovery.openThread(provider: .codex))
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()
        let design = CoreIPC.DesignProposal(from: try #require(discovery.snapshot?.design))
        let team = try #require(await workspace.team(named: "Pool"))
        let order = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: team, workers: ["Backend", "Frontend"], test: "test.js")
        let run = try #require(await workspace.handOver(order))
        _ = try await f.waitGate(direct, runID: run, kind: "plan")
        try await window.core.refresh()
        #expect(await shows(.plan, in: window.model))

        // Looked at, then approved with the window still open.
        workspace.look(at: run)
        await workspace.readCalls()
        #expect(desk.posted.isEmpty && desk.badge == 1 && workspace.waits(run: run))
        center.show(run: run, project: workspace.canonicalProject)
        #expect(workspace.runToShow == run)
        await window.model.approvePlan(version: try #require(window.model.desktop?.plan?.version))

        center.closed(workspace)
        _ = try await f.waitStatus(direct, runID: run, status: "awaiting_human")
        for _ in 0..<60 where desk.posted.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(desk.posted == ["awaiting_human"])
        #expect(desk.badge == 1)

        // Its notice opens the project, and the new window is told which run to show.
        var opened: [URL] = []
        center.openProject = { opened.append($0) }
        center.show(run: run, project: workspace.canonicalProject)
        #expect(opened.map(\.lastPathComponent) == ["project"])
        let again = try await RustWindow.open(f.project, home: f.state)
        again.workspace.callCenter = center
        center.opened(again.workspace)
        #expect(again.workspace.runToShow == run)
        await again.workspace.refreshHistory()
        await again.workspace.readCalls()
        center.releaseFollower(of: again.workspace)
        #expect(desk.posted.count == 1 && desk.badge == 1)
        center.closed(again.workspace)
        #expect(desk.badge == 0)
        await f.stop()
    }

    /// S4: a retry stays in the conversation, and reading an old run leaves the unfinished one as the project's.
    @Test func aRetryStaysInTheConversation() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Pool", team: f.team)
        let window = try await RustWindow.open(f.project, home: f.state)
        let workspace = window.workspace
        let discovery = try #require(workspace.discovery)
        let thread = try #require(await discovery.openThread(provider: .codex)).thread
        #expect(await discovery.sendText("Plan it"))
        _ = try await discovery.waitUntilSettled()
        #expect(await discovery.proposeDesign())
        _ = try await discovery.waitUntilSettled()
        let design = CoreIPC.DesignProposal(from: try #require(discovery.snapshot?.design))
        let team = try #require(await workspace.team(named: "Pool"))
        let order = CoreIPC.HandoverOrder(design: design, preset: "Pool", team: team, workers: ["Backend", "Frontend"], test: "test.js")
        let first = try #require(await workspace.handOver(order))
        _ = try await f.waitGate(direct, runID: first, kind: "plan")
        await window.model.controlRun(.cancel)
        _ = try await f.waitStatus(direct, runID: first, status: "cancelled")
        try await window.core.refresh()
        #expect(await shows(.stopped, in: window.model))
        // Cancelled at the gate: the plan was read, never approved.
        #expect(window.model.desktop?.plan != nil && window.model.desktop?.approvedPlan == nil)
        #expect(cardWidth(window) <= DiscoveryLayoutTests.narrowCard)

        await workspace.retryRun(shareHandoff: false)
        let child = try #require(window.model.run.flatMap { Int64($0.id) })
        #expect(child != first)
        // Before and after the conversation is read again.
        #expect(place(window, from: .thread(thread)) == .thread(thread))
        let fresh = try #require(await discovery.refresh())
        #expect(fresh.currentRun == child)
        #expect(RunPlace.anchor(of: child, in: discovery.talk, runs: fresh.runs) == RunPlace.anchor(of: first, in: discovery.talk, runs: fresh.runs))
        #expect(WorkspaceModel.lastRun(project: workspace.canonicalProject) == child)

        await workspace.open(run: first, remembers: false)
        #expect(!RunPlace.shows(run: first, parent: nil, in: fresh))
        #expect(WorkspaceModel.lastRun(project: workspace.canonicalProject) == child)
        // Coming back to the conversation reads its newest run.
        await workspace.showRun(of: fresh)
        #expect(window.model.run?.id == String(child))
        _ = try await f.waitGate(direct, runID: child, kind: "plan")
        await window.model.controlRun(.cancel)
        await f.stop()
    }

    /// The model applies what it read a moment after the read returns.
    private func shows(_ moment: RunMoment, in model: AppModel) async -> Bool {
        for _ in 0..<60 where RunMoment(model) != moment { try? await Task.sleep(for: .milliseconds(50)) }
        return RunMoment(model) == moment
    }

    private func place(_ window: RustWindow.WindowSession, from current: SidebarItem) -> SidebarItem? {
        window.model.run.flatMap { Int64($0.id) }.map {
            RunPlace.selection(run: $0, parent: window.model.desktop?.facts.parent, from: current,
                               open: window.workspace.discovery?.snapshot, thread: window.workspace.thread(of: $0))
        }
    }

    /// The narrowest width the card at the end of the run can take.
    private func cardWidth(_ window: RustWindow.WindowSession) -> CGFloat {
        guard let moment = RunMoment(window.model) else { return .infinity }
        let card = RunMomentView(model: window.model, workspace: window.workspace, moment: moment, openDetails: {})
        return NSHostingController(rootView: card).sizeThatFits(in: CGSize(width: 1, height: 900)).width
    }

    @Test func ordinaryNewRunRemainsUsableAlongsideP3Discovery() async throws {
        let f = try await WindowTeamFixture.create()
        let direct = try await f.launch()
        try await direct.saveTeam("Direct", team: f.team)

        let window = try await RustWindow.open(f.project, home: f.state)
        let draft = RunDraft(goal: "Direct sum", preset: "Direct", team: f.team, mode: .coordinate, test: "test.js")
        #expect(await window.workspace.createRun(draft))
        #expect(RunDefaults.load(project: window.workspace.canonicalProject)
            == RunDefaults(preset: "Direct", mode: .coordinate, test: "test.js"))
        let runID = try #require(window.model.run.flatMap { Int64($0.id) })
        _ = try await f.waitGate(direct, runID: runID, kind: "plan")
        await window.model.controlRun(.cancel)
        await f.stop()
    }
}

/// Disposable P15 fixture with a real local Git repository (`a.js`, `b.js`, `test.js`) for P3 window tests.
private final class WindowTeamFixture: @unchecked Sendable {
    let root: URL, home: URL, state: URL, project: URL
    let team: [CoreIPC.Agent]
    private var service: Process?

    static func create() async throws -> WindowTeamFixture {
        let fixture = try WindowTeamFixture()
        try await fixture.initGitRepo()
        return fixture
    }

    private init() throws {
        root = URL(filePath: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]!)
        home = URL(filePath: "/private/tmp").appendingPathComponent("p3-win-" + UUID().uuidString)
        state = home.appendingPathComponent("state")
        project = home.appendingPathComponent("project")
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for sub in [".codex", ".claude", ".gemini", ".local/bin", "project", "state", "tmp"] {
            try fm.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let files = [
            "a.js": "// BASE_A",
            "b.js": "// BASE_B",
            "test.js": "require('node:test')('sum',()=>require('node:assert').equal(require('./a.js')+require('./b.js'),3));",
        ]
        for (name, content) in files {
            try Data(content.utf8).write(to: project.appendingPathComponent(name))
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

        var backend = CoreIPC.Agent(name: "Backend", role: .worker, provider: .claude, permission: .edit)
        backend.scope = "a.js"
        var frontend = CoreIPC.Agent(name: "Frontend", role: .worker, provider: .agy, permission: .edit)
        frontend.scope = "b.js"
        frontend.fallbackWorkers = ["Backend"]
        team = [
            CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex),
            backend,
            frontend,
            CoreIPC.Agent(name: "Review", role: .reviewer, provider: .codex),
        ]
    }

    deinit {
        if service?.isRunning == true { kill(service!.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: home)
    }

    private func initGitRepo() async throws {
        @discardableResult func git(_ args: String...) async throws -> Int32 {
            let run = Process()
            run.executableURL = URL(filePath: "/usr/bin/git")
            run.arguments = ["-C", project.path] + args
            run.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
            run.standardOutput = FileHandle.nullDevice
            run.standardError = FileHandle.nullDevice
            try run.run()
            while run.isRunning { try await Task.sleep(for: .milliseconds(20)) }
            return run.terminationStatus
        }
        guard try await git("init", "-q") == 0 else { throw IPCError.invalidRequest }
        _ = try await git("config", "user.name", "Omni Test")
        _ = try await git("config", "user.email", "omni@example.invalid")
        _ = try await git("add", ".")
        guard try await git("commit", "-q", "--no-gpg-sign", "-m", "base") == 0 else { throw IPCError.invalidRequest }
    }

    func launch() async throws -> RustCoreClient {
        let p = Process()
        p.executableURL = root.appendingPathComponent("target/debug/omni-core")
        p.arguments = ["serve"]
        p.currentDirectoryURL = home
        p.environment = ["OMNI_LEGACY_WORKERS": "1", "HOME": home.path, "OMNI_NATIVE_HOME": state.path,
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

    func stop() async {
        guard let p = service else { return }
        service = nil
        kill(p.processIdentifier, SIGTERM)
        for _ in 0..<100 where p.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    func launches(_ providerDir: String) -> Int {
        let file = home.appendingPathComponent(providerDir).appendingPathComponent("pids")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }

    func waitGate(_ client: RustCoreClient, runID: Int64, kind: String,
                  timeout: Duration = .seconds(20)) async throws -> CoreIPC.Gate {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.snapshot(runID)
            if let gate = snap.gate, gate.kind == kind { return gate }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try await client.snapshot(runID)
        guard let gate = final.gate, gate.kind == kind else { throw IPCError.invalidResponse }
        return gate
    }

    func waitStatus(_ client: RustCoreClient, runID: Int64, status: String,
                    timeout: Duration = .seconds(25)) async throws -> CoreIPC.Snapshot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let snap = try await client.snapshot(runID)
            if snap.run.status == status { return snap }
            try await Task.sleep(for: .milliseconds(60))
        }
        let final = try await client.snapshot(runID)
        guard final.run.status == status else { throw IPCError.invalidResponse }
        return final
    }
}

/// Private Unix socket relay (`0o700`) that drops exactly one reply for `dropMethod` after Core accepts it.
private final class TeamDropOnceRelay: @unchecked Sendable {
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
        home = URL(filePath: "/private/tmp").appendingPathComponent("p3-relay-" + UUID().uuidString)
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
