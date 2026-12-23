import AppKit
import Foundation
@testable import OmniCore
import SwiftUI
import Testing
@testable import OmniUI

/// S4: a handed-over run stays in its conversation. These rules decide where it sits and which card shows.
@Suite struct RunInThreadTests {
    private func snapshot(run: Int? = nil, runs: [(id: Int, parent: Int?)]? = nil) throws -> CoreIPC.DiscoverySnapshot {
        let linked = runs.map { rows in
            "[" + rows.map { #"{"id":\#($0.id),"status":"running","parent":\#($0.parent.map(String.init) ?? "null"),"goal_excerpt":"g","last_test_event":null,"last_review_event":null}"# }.joined(separator: ",") + "]"
        }
        let json = #"{"thread":3,"project":"/p","provider":"codex","model":"","version":9,"pending":false,"has_chat":true,"questions":null,"design":null,"approved":false,"assembly":null,"run_id":\#(run.map(String.init) ?? "null"),"entries":[],"next_before":null,"runs":\#(linked ?? "null")}"#
        return try RPC.decoder().decode(CoreIPC.DiscoverySnapshot.self, from: Data(json.utf8))
    }

    private func talk(_ steps: [(op: String, run: Int?)]) throws -> [CoreIPC.DiscoveryEntry] {
        let rows = steps.enumerated().map { index, step in
            #"{"version":\#(index + 1),"op":"\#(step.op)","input":{},"output":null,"state":"done","at":1,"run_id":\#(step.run.map(String.init) ?? "null")}"#
        }
        return try RPC.decoder().decode([CoreIPC.DiscoveryEntry].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
    }

    private func gate(_ kind: String, task: String? = nil) throws -> CoreIPC.Gate {
        let field = task.map { #","task_id":"\#($0)""# } ?? ""
        return try RPC.decoder().decode(CoreIPC.Gate.self, from: Data(#"{"kind":"\#(kind)","version":2\#(field)}"#.utf8))
    }

    @Test func theConversationIsOnItsNewestRun() throws {
        #expect(try snapshot().currentRun == nil)
        // An older Core lists no runs.
        #expect(try snapshot(run: 4).currentRun == 4)
        #expect(try snapshot(run: 4, runs: [(6, 4), (4, nil)]).currentRun == 6)
        // A new message drops the approved design, not the work already done.
        #expect(try snapshot(runs: [(4, nil)]).currentRun == 4)
    }

    @Test func theRunSitsUnderTheHandoverThatStartedIt() throws {
        let entries = try talk([("send", nil), ("design_start_plan", 4), ("send", nil), ("design_start_plan", 7), ("send", nil)])
        #expect(try RunPlace.anchor(of: 7, in: entries, runs: snapshot(runs: [(7, nil), (4, nil)]).runs) == 4)
        // A retry belongs to the hand-over of the run it repeats.
        #expect(try RunPlace.anchor(of: 9, in: entries, runs: snapshot(runs: [(9, 8), (8, 4), (7, nil), (4, nil)]).runs) == 2)
        // The start is on an older page: the run goes last, where it can be seen.
        #expect(try RunPlace.anchor(of: 7, in: talk([("send", nil)]), runs: nil) == nil)
    }

    @Test func theRunIsOnePlaceInOneList() throws {
        let rows = HandoverTalk.rows(try talk([("send", nil), ("design_start_plan", 4), ("send", nil)]))
        #expect(RunPlace.rows(rows, run: 4, anchor: 2).map(\.id) == ["1", "2", "run", "3"])
        #expect(RunPlace.rows(rows, run: 4, anchor: nil).map(\.id) == ["1", "2", "3", "run"])
        #expect(RunPlace.rows(rows, run: nil, anchor: nil).map(\.id) == ["1", "2", "3"])
    }

    @Test func theConversationShowsOnlyItsNewestRun() throws {
        let two = try snapshot(runs: [(7, nil), (4, nil)])
        #expect(RunPlace.shows(run: 7, parent: nil, in: two))
        #expect(!RunPlace.shows(run: 4, parent: nil, in: two))
        #expect(!RunPlace.shows(run: 9, parent: nil, in: two))
        // The person just pressed retry and the conversation has not been read again.
        #expect(RunPlace.shows(run: 8, parent: 7, in: two))
        #expect(!RunPlace.shows(run: 4, parent: nil, in: try snapshot()))
    }

    @Test func aRunOpensInItsConversation() throws {
        let linked = try snapshot(runs: [(4, nil)])
        func place(_ run: Int64, parent: Int64? = nil, at: SidebarItem?, in open: CoreIPC.DiscoverySnapshot?, known: Int64? = nil) -> SidebarItem {
            RunPlace.selection(run: run, parent: parent, from: at, open: open, thread: known)
        }
        #expect(place(4, at: .thread(3), in: linked) == .thread(3))
        // A retry started here is not listed until the conversation is read again.
        #expect(place(5, parent: 4, at: .thread(3), in: linked) == .thread(3))
        #expect(place(8, at: .thread(3), in: linked) == .run("8"))
        // The app starts on the last run and remembers its conversation.
        #expect(place(4, at: .newChat, in: nil, known: 3) == .thread(3))
        #expect(place(4, at: .newChat, in: nil) == .run("4"))
        // The person opened the run page, so it stays.
        #expect(place(4, at: .run("4"), in: linked, known: 3) == .run("4"))
    }

    @Test func eachMomentHasOneCard() throws {
        func moment(_ status: String, gate: CoreIPC.Gate? = nil, stage: Stage = .cook, rejected: Bool = false, tasks: Bool = true) -> RunMoment {
            RunMoment(status: status, gate: gate, stage: stage, isRejected: rejected, hasTasks: tasks)
        }
        #expect(moment("running", stage: .skill, tasks: false) == .planning)
        #expect(try moment("running", gate: gate("plan"), stage: .plan) == .plan)
        #expect(moment("running") == .working)
        #expect(try moment("running", gate: gate("correction")) == .correction)
        #expect(try moment("running", gate: gate("recovery", task: "a")) == .recovery("a"))
        #expect(try moment("running", gate: gate("steering", task: "a")) == .steering)
        // Questions, lookups and graph changes have their own rows in the talk.
        for kind in ["clarification", "tool", "replan"] { #expect(try moment("running", gate: gate(kind)) == .asking) }
        #expect(moment("awaiting_human", stage: .accept) == .result)
        #expect(moment("awaiting_human", stage: .ship) == .accepted)
        #expect(moment("integrated", stage: .ship) == .accepted)
        #expect(moment("rejected", stage: .accept, rejected: true) == .rejected)
        for status in ["failed", "interrupted", "cancelled"] { #expect(moment(status) == .stopped) }
        // A decision is never described as progress.
        for decision in [RunMoment.plan, .correction, .recovery("a"), .steering, .result, .stopped] { #expect(decision.needsPerson) }
        for other in [RunMoment.planning, .working, .asking, .accepted, .rejected] { #expect(!other.needsPerson) }
    }

    @Test func progressNamesWhoIsWorking() {
        func task(_ id: String, _ role: String, _ state: TaskState) -> SquadTask {
            SquadTask(id: id, title: id, role: role, runtime: .codex, model: "", attempt: 1, state: state,
                      scope: Scope(read: [], propose: [], denied: []), filesRead: [], draft: nil)
        }
        func line(_ status: String, _ tasks: [SquadTask], stage: Stage = .cook, _ validation: Validation = Validation()) -> String {
            RunProgressText.line(status: status, stage: stage, tasks: tasks, validation: validation, reviewer: "QA")
        }
        let working = [task("a", "Backend", .proposed), task("b", "Frontend", .running(step: "x")), task("c", "Docs", .waiting)]
        #expect(line("running", working) == "Frontend đang làm · 1/3 tác vụ xong")
        #expect(line("running", []) == "Lead đang lập kế hoạch")
        #expect(line("paused", working) == "Đang tạm dừng · 1/3 tác vụ xong")
        #expect(line("cancelling", working) == "Đang hủy")
        let done = [task("a", "Backend", .proposed)]
        var validation = Validation()
        validation.build = .running
        #expect(line("running", done, stage: .check, validation) == "Đang build")
        validation.build = .passed
        validation.tests = .running
        #expect(line("running", done, stage: .check, validation) == "Đang chạy test")
        validation.tests = .passed
        #expect(line("running", done, stage: .check, validation) == "QA đang kiểm lại")
        validation.revalidating = true
        validation.tests = .running
        #expect(line("running", done, stage: .check, validation) == "Đang chạy lại test sau khi sửa")
    }
}

/// Every decision fits a conversation beside the sidebar and the side pane, with long names in it.
@MainActor
@Suite struct RunCardLayoutTests {
    private struct StillCore: OmniCore {
        let events: AsyncStream<CoreEvent>
        init(_ state: DesktopState) {
            events = AsyncStream { stream in
                stream.yield(CoreEvent(seq: 1, at: Date(), payload: .connection(state: .connected)))
                stream.yield(CoreEvent(seq: 2, at: Date(), payload: .desktop(state: state, entries: [])))
                stream.finish()
            }
        }
        func openProject(at url: URL) async throws {}
        func createRun(goal: String, presetID: String, mode: RunMode) async throws -> String { "" }
        func approvePlan(runID: String) async throws {}
        func requestPlanChange(runID: String, note: String) async throws {}
        func retryTask(taskID: String, model: String, from start: RetryStart) async throws {}
        func cancelTask(taskID: String) async throws {}
        func stopTurn(taskID: String) async throws {}
        func sendCorrection(taskID: String, findingIDs: [String], note: String) async throws {}
        func acceptProposal(taskID: String) async throws {}
        func rejectProposal(taskID: String) async throws {}
        func exportPatch(runID: String, to url: URL) async throws {}
        func sendLeadMessage(runID: String, text: String) async throws {}
        func updatePermissions(presetID: String, changes: [PermissionChange]) async throws {}
    }

    private static let long = "Viết lại phần tính tổng giỏ hàng để dùng chung cho trang thanh toán và trang lịch sử đơn hàng"
    private static let team = #"[{"name":"Lead","role":"lead","provider":"codex","connection":"cli","permission":"prompt"},{"name":"Backend","role":"worker","provider":"claude","connection":"cli","permission":"edit","scope":"src/checkout/cart/total/calculate-order-total.js"},{"name":"QA","role":"reviewer","provider":"codex","connection":"cli","permission":"prompt"}]"#

    private func model(status: String = "running", gate: String) async throws -> AppModel {
        let node = { (id: String) in #"{"id":"\#(id)","worker":"Backend","task":"\#(Self.long)","status":"completed","depends_on":[],"writes":["src/checkout/cart/total/calculate-order-total.js"],"wave":1}"# }
        let json = #"{"run":{"id":7,"key":"k","project":"/p","goal":"Goal","status":"\#(status)","phase":"cook","started":1800000000,"test":"test.js","team":\#(Self.team),"rehearsal":false,"coordinated":true,"interactive":true},"graph":{"id":7,"status":"running","attempt":1,"tasks":[\#(node("a")),\#(node("b"))],"shared_files":{},"workspace_digest":"d"},"through_seq":1,"gate":\#(gate),"turns":[],"chat_open":true}"#
        let snapshot = try RPC.decoder().decode(CoreIPC.Snapshot.self, from: Data(json.utf8))
        let model = AppModel(core: StillCore(Projection().render(snapshot, manifest: nil, files: [], evidence: nil, problem: nil)))
        await model.listen()
        return model
    }

    private func width(_ model: AppModel) throws -> CGFloat {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let card = RunMomentView(model: model, workspace: nil, moment: try #require(RunMoment(model)), openDetails: {})
        return NSHostingController(rootView: card).sizeThatFits(in: CGSize(width: 1, height: 900)).width
    }

    @Test func decisionsFitANarrowConversation() async throws {
        let finding = { (id: String, task: String) in #"{"id":"\#(id)","task_id":"\#(task)","severity":"must_fix","title":"\#(Self.long)","suggestion":"\#(Self.long)","path":"src/checkout/cart/total/calculate-order-total.js","line":3}"# }
        let gates: [(RunMoment, String)] = [
            (.correction, #"{"kind":"correction","version":1,"findings":[\#(finding("F1", "a")),\#(finding("F2", "b"))]}"#),
            (.correction, #"{"kind":"correction","version":1,"findings":[\#(finding("F1", ""))]}"#),
            (.recovery("a"), #"{"kind":"recovery","version":1,"task_id":"a"}"#),
            (.steering, #"{"kind":"steering","request_id":"s1","version":1,"base_revision":0,"base_digest":"d","task_id":"b","before":"\#(Self.long)","after":"\#(Self.long)","proposal_digest":"p"}"#),
        ]
        for (moment, gate) in gates {
            let model = try await model(gate: gate)
            #expect(RunMoment(model) == moment)
            let width = try width(model)
            #expect(width > 0 && width <= DiscoveryLayoutTests.narrowCard, "\(moment) needs \(width) pt")
        }
        for status in ["failed", "paused", "running"] {
            let width = try width(try await model(status: status, gate: "null"))
            #expect(width <= DiscoveryLayoutTests.narrowCard, "\(status) needs \(width) pt")
        }
    }
}
