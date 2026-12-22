import AppKit
import OmniCore
import SwiftUI
import Testing
@testable import OmniUI

/// U1: the New Run sheet says in one line how the run will work.
struct RunSummaryTests {
    private static func editor(_ name: String, _ scope: String?, also: [String]? = nil, shared: [String]? = nil) -> CoreIPC.Agent {
        var agent = CoreIPC.Agent(name: name, role: .worker, provider: .claude, permission: .edit)
        agent.scope = scope
        agent.editFiles = also
        agent.sharedFiles = shared
        return agent
    }

    private static let lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex)
    private static let reviewer = CoreIPC.Agent(name: "QA", role: .reviewer, provider: .codex)
    private static let team = [lead, editor("A", "a.js", shared: ["s.js"]), editor("B", "b.js", shared: ["s.js"]), reviewer]

    @Test func theLineNamesModeTestAndDistinctFiles() {
        var draft = RunDraft(preset: "T", team: Self.team, mode: .coordinate, test: " test/sum.test.js ")
        #expect(RunSummaryText.how(draft) == "Điều phối · test/sum.test.js · 2 worker sửa 3 tệp")
        draft.test = ""
        #expect(RunSummaryText.how(draft) == "Điều phối · chưa có tệp test · 2 worker sửa 3 tệp")
        draft.team = [Self.lead, Self.reviewer]
        draft.mode = .develop
        #expect(RunSummaryText.how(draft) == "Phát triển · chưa có tệp test · chưa có worker sửa tệp")
        draft.mode = .rehearse
        #expect(RunSummaryText.how(draft) == "Diễn tập · không gọi CLI")
        draft.mode = .live
        #expect(RunSummaryText.how(draft) == "Live · chỉ trả lời bằng văn bản")
    }

    @Test func advancedSaysWhatIsOn() {
        var draft = RunDraft(preset: "T", team: Self.team, mode: .coordinate, test: "t.js")
        #expect(RunSummaryText.advanced(draft) == "Đang dùng mặc định")
        draft.askQuestions = true
        draft.manualRecovery = true
        draft.leadNotes = [CoreIPC.NoteRef(id: 1, version: 1, digest: "d")]
        draft.executionPolicy = CoreIPC.ExecutionPolicy(workerContext: .task, workspace: .isolated)
        #expect(RunSummaryText.advanced(draft) == "Đang bật: Lead hỏi lại · 1 ghi chú · khôi phục thủ công · lịch tự đặt")
    }

    @Test @MainActor func theSheetStartsOnTheLastPresetWhileItExists() {
        let last = RunDefaults(preset: "B", mode: .coordinate, test: "t.js")
        #expect(CoreNewRunSheet.firstTeam(seed: nil, presets: ["A", "B"], defaults: last) == .preset("B"))
        #expect(CoreNewRunSheet.firstTeam(seed: nil, presets: ["A", "C"], defaults: last) == nil)
        #expect(CoreNewRunSheet.firstTeam(seed: nil, presets: ["A"], defaults: last) == .preset("A"))
        #expect(CoreNewRunSheet.firstTeam(seed: nil, presets: ["A", "B"], defaults: nil) == nil)
        var seed = RunDraft(preset: "", team: Self.team)
        seed.repeatsRun = "7"
        #expect(CoreNewRunSheet.firstTeam(seed: seed, presets: ["B"], defaults: last) == .run)
    }

    @Test func theFooterSaysWhatStillStopsTheRun() {
        #expect(RunSummaryText.blocker(nil, policyAccepted: true, connected: true) == "Chọn đội để tiếp tục.")
        var draft = RunDraft(preset: "A", team: Self.team)
        draft.mode = .coordinate
        #expect(RunSummaryText.blocker(draft, policyAccepted: true, connected: true)
            == "\(draft.problems[0]) Còn \(draft.problems.count - 1) mục khác.")
        draft.goal = "Cộng hai số"
        draft.test = "test/sum.test.js"
        #expect(draft.problems.isEmpty)
        #expect(RunSummaryText.blocker(draft, policyAccepted: true, connected: true) == nil)
        #expect(RunSummaryText.blocker(draft, policyAccepted: false, connected: true)?.contains("Tùy chọn nâng cao") == true)
        #expect(RunSummaryText.blocker(draft, policyAccepted: true, connected: false)?.contains("Core") == true)
    }

    @Test func aRehearsalClaimsNoFileAccess() {
        let agent = Self.team[1]
        #expect(RunSummaryText.files(agent, mode: .coordinate) == "phạm vi: a.js · dùng chung: s.js")
        #expect(RunSummaryText.files(agent, mode: .rehearse) == nil)
        #expect(RunSummaryText.files(agent, mode: .live) == nil)
        #expect(RunSummaryText.files(Self.editor("A", nil), mode: .develop) == "chưa cấp tệp nào")
        #expect(RunSummaryText.files(Self.lead, mode: .develop) == nil)
    }
}
