import Foundation
import Testing
@testable import OmniCore

/// B1a: how the app picks, sends and names an autonomy profile.
@Suite struct AutonomyTests {
    private func health(_ extra: String = "") throws -> CoreIPC.Health {
        try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"1","methods":["v1.execution_report"]\#(extra)}"#.utf8))
    }

    private let offered = #","autonomy_capabilities":{"version":1,"profiles":["strict","balanced","trusted_local","later"],"auto_correction_rounds":2}"#

    @Test func onlyAKnownVersionOffersProfiles() throws {
        #expect(WorkerSupport(health: try health()).autonomy == [])
        #expect(WorkerSupport(health: try health(offered)).autonomy == [.strict, .balanced, .trustedLocal])
        #expect(WorkerSupport(health: try health(#","autonomy_capabilities":{"version":2,"profiles":["strict"]}"#)).autonomy == [])
        #expect(WorkerSupport(health: try health(#","autonomy_capabilities":"soon""#)).autonomy == [])
    }

    @Test func aConnectionWithoutTheProfileRefusesInsteadOfDroppingIt() throws {
        let policy = CoreIPC.ExecutionPolicy(autonomy: .balanced)
        #expect(WorkerSupport(health: try health(offered)).issues(policy).isEmpty)
        #expect(WorkerSupport(health: try health()).issues(policy).first?.contains("Cân bằng") == true)
    }

    @Test func thePolicyKeepsTheProfileAndRefusesOneItDoesNotKnow() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let sent = try encoder.encode(CoreIPC.ExecutionPolicy(autonomy: .trustedLocal))
        #expect(String(decoding: sent, as: UTF8.self) == #"{"autonomy":"trusted_local"}"#)
        let back = try RPC.decoder().decode(CoreIPC.ExecutionPolicy.self, from: sent)
        #expect(back.autonomy == .trustedLocal && back.isRepresentable)
        let newer = try RPC.decoder().decode(CoreIPC.ExecutionPolicy.self, from: Data(#"{"autonomy":"full"}"#.utf8))
        #expect(newer.autonomy == nil && !newer.isRepresentable)
    }

    @Test func aProfileAloneUsesTheIsolatedDefaults() {
        #expect(CoreIPC.ExecutionPolicy.composed(nil, autonomy: nil) == nil)
        #expect(CoreIPC.ExecutionPolicy.composed(nil, autonomy: .balanced)
                == .init(workerContext: .task, workspace: .isolated, autonomy: .balanced))
        let own = CoreIPC.ExecutionPolicy(maxParallel: 1)
        #expect(CoreIPC.ExecutionPolicy.composed(own, autonomy: nil) == own)
        #expect(CoreIPC.ExecutionPolicy.composed(own, autonomy: .strict) == .init(maxParallel: 1, autonomy: .strict))
    }

    @Test func theCardNoticesAnotherProfile() {
        let order = CoreIPC.HandoverOrder(design: .init(goal: "a", approach: "b", acceptance: "c"), preset: "Web", team: [],
                                          workers: [], test: "t.js", executionPolicy: .composed(nil, autonomy: .balanced))
        func assembly(_ autonomy: CoreIPC.Autonomy?) -> CoreIPC.DiscoveryAssembly {
            .init(preset: "Web", presetDigest: "p", test: "t.js", team: [], reason: "r", goal: order.design.sharedGoal,
                  digest: "d", workerQuestions: false, executionPolicy: .init(workerContext: .task, workspace: .isolated, autonomy: autonomy))
        }
        #expect(order.difference(from: assembly(.balanced)) == nil)
        #expect(order.difference(from: assembly(nil)) == "tùy chọn chạy")
        #expect(order.difference(from: assembly(.trustedLocal)) == "tùy chọn chạy")
    }

    @Test func aNewProjectStartsBalancedAndAnOldOneKeepsItsBehaviour() throws {
        let store = try #require(UserDefaults(suiteName: "autonomy-\(UUID().uuidString)"))
        let all = CoreIPC.Autonomy.allCases
        #expect(AutonomyDefault.start(project: "/p", isNew: true, offered: all, in: store) == .balanced)
        #expect(AutonomyDefault.start(project: "/p", isNew: false, offered: all, in: store) == nil)
        #expect(AutonomyDefault.start(project: "/p", isNew: true, offered: [], in: store) == nil)
        AutonomyDefault.save(.strict, project: "/p", in: store)
        #expect(AutonomyDefault.start(project: "/p", isNew: false, offered: all, in: store) == .strict)
        // "Không đặt" is a choice too: a new project must not go back to balanced.
        AutonomyDefault.save(nil, project: "/p", in: store)
        #expect(AutonomyDefault.start(project: "/p", isNew: true, offered: all, in: store) == nil)
        #expect(AutonomyDefault.start(project: "/other", isNew: true, offered: all, in: store) == .balanced)
    }

    @Test func aRepeatedRunKeepsItsProfileApartFromItsSchedule() {
        var draft = RunDraft(preset: "Web", team: [], mode: .coordinate)
        draft.use(policy: .init(maxParallel: 2, autonomy: .strict))
        #expect(draft.autonomy == .strict && draft.executionPolicy == .init(maxParallel: 2))
        #expect(draft.submittedPolicy == .init(maxParallel: 2, autonomy: .strict))
        draft.mode = .live
        // A profile is only for a coordinated run. It must not stop the other modes.
        #expect(draft.submittedPolicy == nil)
    }

    @Test func aFindingWithNoTaskGoesToTheTaskThePersonChooses() throws {
        let gate = try RPC.decoder().decode(CoreIPC.Gate.self, from: Data(#"""
            {"kind":"correction","version":1,"findings":[
             {"id":"F1","task_id":"","severity":"must_fix","title":"t","suggestion":"s"},
             {"id":"F2","task_id":"b","severity":"must_fix","title":"t","suggestion":"s"}]}
            """#.utf8))
        func ids(_ task: String, assign: Bool) -> [String] {
            gate.correctable(for: task, tasks: ["a", "b"], canAssign: assign).map(\.id)
        }
        #expect(ids("a", assign: true) == ["F1"] && ids("b", assign: true) == ["F1", "F2"])
        // An older Core refuses it, so it is never offered there.
        #expect(ids("a", assign: false) == [] && ids("b", assign: false) == ["F2"])
        #expect(ids("gone", assign: true) == [])
    }

    @Test func assigningNeedsCoreToSaySo() throws {
        #expect(!(try health(offered)).canAssignFindings)
        #expect(try health(offered.replacingOccurrences(of: #""auto"#, with: #""assign_findings":true,"auto"#)).canAssignFindings)
        #expect(!(try health(#","autonomy_capabilities":{"version":2,"assign_findings":true}"#)).canAssignFindings)
    }

    @Test func theJournalSaysWhoDecided() throws {
        func item(_ kind: String, _ agent: String, _ data: String) throws -> CoreIPC.TimelineItem {
            try RPC.decoder().decode(CoreIPC.TimelineItem.self, from: Data(
                #"{"seq":1,"at":1,"phase":"check","agent":"\#(agent)","kind":"\#(kind)","data":\#(data)}"#.utf8))
        }
        let own = try item("correction_requested", "Core",
                           #"{"version":1,"decided_by":"profile","profile":"balanced","round":1,"task_ids":["a","b"],"finding_ids":["F1","F2"]}"#)
        #expect(own.text == "Core tự gửi yêu cầu sửa vòng 1 theo mức Cân bằng: F1, F2")
        #expect(own.category != .command)
        let human = try item("correction_requested", "Human", #"{"version":1,"task_id":"a","finding_ids":["F1"]}"#)
        #expect(human.text == "Bạn gửi yêu cầu sửa a: F1" && human.category == .command)
        let replan = try item("replan_applied", "Core",
                              #"{"request_id":"r1","graph_version":2,"decided_by":"profile","profile":"trusted_local"}"#)
        #expect(replan.text == "Core tự chấp nhận r1 theo mức Tin cậy trên máy: đồ thị v2" && replan.category != .approval)
        #expect(try item("correction_proposed", "Core", "{}").text == "Core xét yêu cầu sửa của reviewer")
    }
}
