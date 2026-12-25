import AppKit
import Foundation
@testable import OmniCore
import OmniMock
import SwiftUI
import Testing
@testable import OmniUI

/// K3b: what the message box, the talk and the hand-over card say about chat, teams and CLIs.
@Suite struct ConversationViewTests {
    /// The names in the box stood far apart because each took its whole limit.
    @Test @MainActor func aNameTakesItsOwnWidthUpToTheLimit() {
        func width(_ text: String) -> CGFloat {
            NSHostingView(rootView: AtMost(width: 130) { Text(text).lineLimit(1) }).fittingSize.width
        }
        #expect(width("shop") > 10 && width("shop") < 60)
        #expect(width(String(repeating: "shop-web ", count: 20)) <= 130)
    }


    private func entry(_ version: Int, _ provider: String? = nil, op: String = "discovery_send", state: String = "done",
                       output: String = #"{"reply":"ok"}"#) throws -> CoreIPC.DiscoveryEntry {
        try RPC.decoder().decode(CoreIPC.DiscoveryEntry.self, from: Data(
            #"{"version":\#(version),"op":"\#(op)","input":{"text":"hi"},"output":\#(output),"state":"\#(state)","at":1,"run_id":null\#(provider.map { #","lead":{"provider":"\#($0)","model":"","effort":""}"# } ?? "")}"#.utf8))
    }

    @Test func theTalkMarksWhereTheCLIChanged() throws {
        let talk = [try entry(1, "claude"), try entry(2, "claude"), try entry(3, "codex", state: "failed", output: #"{"reason":"quota"}"#),
                    try entry(4, "claude"), try entry(5, "codex"), try entry(6, "codex", state: "pending", output: "null")]
        // A failed turn never took the conversation over, so nothing changed back after it.
        #expect(ConversationText.changes(in: talk) == [5: "Từ đây Codex CLI trả lời"])
        // A Core with one CLI per conversation names nobody.
        #expect(ConversationText.changes(in: [try entry(1), try entry(2)]).isEmpty)
        // A turn still running already goes to the new CLI.
        #expect(ConversationText.changes(in: [try entry(1, "claude"), try entry(2, "agy", state: "pending", output: "null")]).keys.sorted() == [2])
    }

    @Test func aReplySaysWhatWasLeftOut() throws {
        #expect(ConversationText.notes(try entry(1)).isEmpty)
        let long = try entry(1, output: #"{"reply":"ok","cut":true,"masked":2}"#)
        #expect(ConversationText.notes(long).count == 2)
        #expect(ConversationText.notes(long).contains { $0.contains("2 đoạn") })
        // Going on is offered by its own row.
        #expect(ConversationText.notes(try entry(1, output: #"{"reply":"ok","partial":true}"#)).isEmpty)
    }

    @Test func theBoxSaysWhoItWritesTo() {
        #expect(ConversationText.prompt(.chat, lead: .claude) == "Nhắn cho Claude Code")
        #expect(ConversationText.prompt(.team, lead: .claude) == "Mô tả việc cần đội làm")
        #expect(!ConversationText.hint(.chat, lead: .claude, hasDraft: false, offersTeam: true).contains("Lead"))
        #expect(ConversationText.hint(.team, lead: .claude, hasDraft: false, offersTeam: true).contains("Giao cho đội"))
        #expect(ConversationText.hint(.team, lead: .codex, hasDraft: true, offersTeam: true).contains("soạn lại"))
        #expect(!ConversationText.hint(.chat, lead: .claude, hasDraft: false, offersTeam: false).contains("Đội làm"))
    }

    @Test func theBoxSaysWhyChatOrTeamCannotChange() {
        #expect(ConversationText.destinationIsFixed(isPending: false, activeRun: nil) == nil)
        #expect(ConversationText.destinationIsFixed(isPending: true, activeRun: nil)?.contains("Đợi câu trả lời") == true)
        #expect(ConversationText.destinationIsFixed(isPending: false, activeRun: 7)?.contains("run #7") == true)
    }

    @Test func aLongReplyKeepsEveryLineAcrossItsBlocks() {
        let short = "một\nhai"
        #expect(ReplyText.blocks(short) == [short])
        let long = (1...4000).map { "Dòng số \($0) của câu trả lời dài" }.joined(separator: "\n")
        let blocks = ReplyText.blocks(long)
        #expect(blocks.count > 1 && blocks.joined(separator: "\n") == long)
        #expect(blocks.dropLast().allSatisfy { $0.utf8.count <= ReplyText.blockBytes })
        // More text only touches the last block, so a running reply does not lay everything out again.
        #expect(Array(ReplyText.blocks(long + "\nthêm").prefix(blocks.count - 1)) == Array(blocks.dropLast()))
        let line = String(repeating: "ộ", count: 30_000)
        #expect(ReplyText.blocks(line) == [line])
    }

    @Test func aHiddenLineIsMarkedInVietnamese() {
        #expect(ReplyText.shown("a\n[Omni: block hidden, possible credential]\nb") == "a\n[Omni đã ẩn đoạn này]\nb")
    }

    @Test func leadAndReviewerOnOneCLIIsSaid() {
        let team = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), CoreIPC.Agent(name: "Kiểm", role: .reviewer, provider: .codex)]
        #expect(HandoverTeam.sharedCLI(team)?.contains("Codex CLI") == true)
        #expect(HandoverTeam.sharedCLI(team.led(by: .init(provider: .claude, model: ""))) == nil)
    }

    @Test func anyTeamCanTakeTheWorkWhenCoreLetsTheLeadBeChosen() {
        let lead = CoreIPC.LeadRequirement(provider: .claude, model: "")
        var editor = CoreIPC.Agent(name: "Backend", role: .worker, provider: .codex, permission: .edit)
        editor.scope = "a.js"
        let saved = [CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex), editor, CoreIPC.Agent(name: "Kiểm", role: .reviewer, provider: .agy)]
        func issue(_ choice: CoreIPC.TeamLead?) -> HandoverIssue? {
            let team = choice == .conversation ? saved.led(by: lead) : saved
            let order = CoreIPC.HandoverOrder(design: .init(goal: "a", approach: "b", acceptance: "c"), preset: "Web", team: team,
                                              workers: ["Backend"], test: "test.js", teamLead: choice)
            return .first(order: order, preset: team, teams: ["Web"], lead: lead, catalogs: [:], hasTest: true, activeRun: nil)
        }
        #expect(issue(nil)?.fix == .createTeam)
        #expect(issue(.conversation) == nil && issue(.preset) == nil)
    }

    @Test func theReadingQuestionCoversAnyCLI() {
        let any = ProjectReadText.question(lead: nil)
        #expect(any.contains("CLI bạn chọn") && any.contains("về sau") && any.contains("không bắt được mọi trường hợp"))
        #expect(!any.contains("Lead"))
    }
}
