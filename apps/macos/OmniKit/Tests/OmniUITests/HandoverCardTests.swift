import Foundation
@testable import OmniCore
import Testing
@testable import OmniUI

/// What the hand-over card offers first and what still stops its button.
@Suite struct HandoverCardTests {
    private let lead = CoreIPC.LeadRequirement(provider: .codex, model: "")

    private func agent(_ name: String, _ role: CoreIPC.Role, _ provider: Runtime = .codex, file: String? = nil) -> CoreIPC.Agent {
        var agent = CoreIPC.Agent(name: name, role: role, provider: provider, permission: file == nil ? .prompt : .edit)
        agent.scope = file
        return agent
    }

    private func issue(teams: [String] = ["Web"], team: [CoreIPC.Agent]? = nil, workers: Set<String> = ["Backend"],
                       test: String = "test.js", hasTest: Bool = true, activeRun: Int64? = nil,
                       design: CoreIPC.DesignProposal = .init(goal: "a", approach: "b", acceptance: "c"))
        -> HandoverIssue? {
        let team = team ?? [agent("Lead", .lead), agent("Backend", .worker, file: "a.js"), agent("Review", .reviewer)]
        let order = CoreIPC.HandoverOrder(design: design, preset: "Web", team: team, workers: workers, test: test)
        return HandoverIssue.first(order: order, preset: team, teams: teams, lead: lead, catalogs: [:], hasTest: hasTest, activeRun: activeRun)
    }

    @Test func aCompleteCardHasNothingInTheWay() {
        #expect(issue() == nil)
    }

    @Test func theFirstMissingThingIsNamedWithItsFix() {
        #expect(issue(teams: [])?.fix == .createTeam)
        #expect(issue(team: [agent("Lead", .lead, .claude), agent("Backend", .worker, file: "a.js")])?.fix == .createTeam)
        #expect(issue(design: .init(goal: "a", approach: " ", acceptance: "c"))?.fix == .editText)
        #expect(issue(test: "  ")?.fix == .chooseTest)
        // Core runs one work item per project.
        #expect(issue(activeRun: 7)?.fix == .openRun(7))
        // Core only finds a missing test after the run has started.
        #expect(issue(hasTest: false)?.fix == .chooseTest)
        #expect(issue(hasTest: false)?.text.contains("test.js") == true)
        #expect(issue(workers: [])?.fix == .chooseWorkers)
        let open = [agent("Lead", .lead), agent("Backend", .worker), agent("Review", .reviewer)]
        #expect(issue(team: open)?.fix == .editTeam)
        #expect(issue(test: "a.js")?.fix != nil)
    }

    @Test func theTeamStartsFromTheLatestChoice() {
        #expect(HandoverTeam.candidates(reviewed: "R", picked: "P", lastRun: "L", teams: ["A", "L", "P", "R"]) == ["R", "P", "L", "A"])
        #expect(HandoverTeam.candidates(reviewed: nil, picked: "Đã xóa", lastRun: "L", teams: ["A", "L"]) == ["L", "A"])
        #expect(HandoverTeam.candidates(reviewed: nil, picked: nil, lastRun: nil, teams: []) == [])
    }

    @Test func oneHandoverIsOneLineOfTheTalk() throws {
        func entry(_ version: Int, _ op: String, _ input: String = "{}", run: Int? = nil) -> String {
            #"{"version":\#(version),"op":"\#(op)","input":\#(input),"output":null,"state":"done","at":1,"run_id":\#(run.map(String.init) ?? "null")}"#
        }
        let approve = #"{"digest":"d","decision":"approve"}"#, reject = #"{"digest":"d","decision":"reject"}"#
        let picked = #"{"preset":"Web","test":"t.js","workers":["Backend"]}"#, asked = #"{"preset":"Web","test":"t.js"}"#
        let json = "[" + [entry(1, "send", #"{"text":"hi"}"#), entry(2, "design_decide", reject), entry(3, "design_edit"),
                          entry(4, "design_decide", approve), entry(5, "team_propose", asked), entry(6, "team_propose", picked),
                          entry(7, "design_start_plan", run: 1), entry(8, "design_decide", approve),
                          entry(9, "team_propose", picked), entry(10, "design_start_plan", run: 2),
                          entry(11, "design_decide", approve)].joined(separator: ",") + "]"
        let entries = try RPC.decoder().decode([CoreIPC.DiscoveryEntry].self, from: Data(json.utf8))
        let rows = HandoverTalk.rows(entries)
        // Run 1: the Lead chose a team first, so that step and the approval before it stand on their own.
        // Run 2: one press, one line. An approval that has not led to a run stays visible.
        #expect(rows.map(\.entry.version) == [1, 2, 3, 4, 5, 7, 10, 11])
        #expect(rows.compactMap(\.team) == ["Web · Backend", "Web · Backend"])
    }

    @Test func aTestIsStoredRelativeToTheProject() {
        #expect(HandoverTeam.relative(URL(filePath: "/p/shop/test/sum.test.js"), to: "/p/shop") == "test/sum.test.js")
        #expect(HandoverTeam.relative(URL(filePath: "/p/shop-other/a.js"), to: "/p/shop") == nil)
        #expect(HandoverTeam.relative(URL(filePath: "/p/shop"), to: "/p/shop") == nil)
    }

    @MainActor @Test func onlyAFileInsideTheProjectIsATest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omni-handover-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("test"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("test/sum.test.js"))
        #expect(HandoverTeam.hasFile("test/sum.test.js", in: root.path))
        #expect(!HandoverTeam.hasFile("test", in: root.path))
        #expect(!HandoverTeam.hasFile("missing.js", in: root.path))
        #expect(!HandoverTeam.hasFile("../" + root.lastPathComponent + "/test/sum.test.js", in: root.path))
    }
}

/// B1a on the run screen.
@MainActor @Suite struct AutonomyPresentationTests {
    private func gate(_ finding: String) throws -> CoreIPC.Gate {
        try RPC.decoder().decode(CoreIPC.Gate.self, from: Data(
            #"{"kind":"correction","version":1,"findings":[{"id":"F1","task_id":"\#(finding)","severity":"must_fix","title":"t","suggestion":"s"}]}"#.utf8))
    }

    @Test func aFindingWithoutATaskOffersNoButton() throws {
        #expect(GateBanner.hasNoTarget(try gate(""), taskIDs: ["a"]))
        #expect(!GateBanner.hasNoTarget(try gate("a"), taskIDs: ["a"]))
    }

    @Test func theReviewedPolicyNamesItsProfileFirst() {
        let rows = ExecutionPolicySummary.rows(.init(autonomy: .balanced))
        #expect(rows.first?.0 == "Mức tự chủ" && rows.first?.1 == "Cân bằng")
        #expect(!ExecutionPolicySummary.rows(.init()).contains { $0.0 == "Mức tự chủ" })
    }

    @Test func thePickerHidesFromACoreWithoutProfiles() {
        #expect(!AutonomyPicker.isShown(nil, support: .none))
        #expect(AutonomyPicker.isShown(.strict, support: .none))
    }
}
