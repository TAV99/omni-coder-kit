import Foundation
import Testing
@testable import OmniCore

/// K3b: chat or team, any CLI, long answers and the note, as the app reads them from Core.
@Suite struct ConversationTests {
    private static let full = #","conversation_capabilities":{"version":1,"direct":true,"change_lead":true,"note":true,"team_lead":["conversation","preset"],"read_scopes":["project","all"],"reply_bytes":131072,"preview_from":true}"#

    private func client(_ extra: String) throws -> RustCoreClient {
        let methods = #"["v1.discovery_send","v1.discovery_preview","v1.design_propose","v1.team_propose","v1.team_route","v1.thread_note","v1.project_read"]"#
        let health = try RPC.decoder().decode(CoreIPC.Health.self, from: Data(
            #"{"protocol":1,"pid":1,"running":0,"version":"1","methods":\#(methods),"project_read_capabilities":{"version":1}\#(extra)}"#.utf8))
        return RustCoreClient(health: health, home: URL(filePath: "/private/tmp/omni-unused"))
    }

    private func entry(_ output: String, lead: String? = nil) throws -> CoreIPC.DiscoveryEntry {
        try RPC.decoder().decode(CoreIPC.DiscoveryEntry.self, from: Data(
            #"{"version":1,"op":"send","input":{"text":"hi"},"output":\#(output),"state":"done","at":1,"run_id":null\#(lead.map { #","lead":\#($0)"# } ?? "")}"#.utf8))
    }

    // MARK: Capabilities

    @Test func eachChoiceNeedsCoreToNameIt() throws {
        let new = try client(Self.full)
        #expect(new.supportsDirectChat && new.supportsLeadChange && new.supportsThreadNote && new.supportsTeamLeadChoice && new.supportsReadScopes)
        let first = try client(#","conversation_capabilities":{"version":1,"direct":true,"change_lead":true,"reply_bytes":131072,"preview_from":true}"#)
        #expect(first.supportsDirectChat && first.supportsLeadChange)
        #expect(!first.supportsThreadNote && !first.supportsTeamLeadChoice && !first.supportsReadScopes)
        for old in ["", #","conversation_capabilities":{"version":2,"direct":true}"#, #","conversation_capabilities":[]"#] {
            let core = try client(old)
            #expect(!core.supportsDirectChat && !core.supportsLeadChange && !core.supportsTeamLeadChoice)
        }
    }

    @Test func anOlderCoreIsNeverSentANewField() async throws {
        let old = try client("")
        let options = CoreIPC.TurnOptions(direct: true, lead: .init(provider: .claude, model: ""))
        await #expect(throws: IPCError.self) { try await old.discoverySend(thread: 1, version: 0, key: "k", text: "hi", options: options) }
        await #expect(throws: IPCError.self) { try await old.designPropose(thread: 1, version: 0, key: "k", options: .init(text: "hi")) }
        await #expect(throws: IPCError.self) {
            try await old.teamPropose(thread: 1, version: 1, key: "k", preset: "P", test: "t.js", lead: .conversation)
        }
    }

    // MARK: Saved requests

    @Test func aRequestSavedByAnOlderAppStillOpens() throws {
        let saved = Data(#"{"project":"/p","thread":3,"version":2,"key":"k","payload":{"text":{"_0":"xin chào"}}}"#.utf8)
        let old = try JSONDecoder().decode(DiscoveryOutstanding.self, from: saved)
        #expect(old.payload == .text("xin chào") && old.options == nil)
        let new = DiscoveryOutstanding(project: "/p", thread: 3, version: 2, key: "k", payload: .designPropose,
                                       options: .init(lead: .init(provider: .agy, model: "m"), text: "Sửa giỏ hàng", teamLead: .preset))
        #expect(try JSONDecoder().decode(DiscoveryOutstanding.self, from: JSONEncoder().encode(new)) == new)
    }

    // MARK: Entries

    @Test func aReplyCarriesItsWriterAndWhatHappenedToIt() throws {
        let plain = try entry(#"{"reply":"ok"}"#)
        #expect(plain.writer == nil && !plain.isPartial && !plain.isCut && plain.maskedBlocks == 0)
        let long = try entry(#"{"reply":"ok","partial":true,"cut":true,"masked":2}"#, lead: #"{"provider":"claude","model":"opus","effort":"high"}"#)
        #expect(long.writer == .init(provider: .claude, model: "opus", effort: "high"))
        #expect(long.isPartial && long.isCut && long.maskedBlocks == 2)
        // A CLI this build does not know never hides the reply.
        #expect(try entry(#"{"reply":"ok"}"#, lead: #"{"provider":"later","model":""}"#).writer == nil)
        #expect(try entry(#"{"reply":"ok"}"#, lead: #"{"provider":"agy","model":""}"#).writer == .init(provider: .agy, model: ""))
        #expect(DiscoveryText.failure("credential_refused").contains("mật khẩu"))
    }

    @Test func theNextMessagesContextIsReadWhenCoreHasIt() throws {
        func snapshot(_ context: String) throws -> CoreIPC.DiscoverySnapshot {
            try RPC.decoder().decode(CoreIPC.DiscoverySnapshot.self, from: Data(
                #"{"thread":1,"project":"/p","provider":"codex","model":"","version":3,"pending":false,"has_chat":true,"approved":false,"entries":[]\#(context)}"#.utf8))
        }
        #expect(try snapshot("").nextContext == nil)
        let read = try #require(try snapshot(#","context":{"note":{"text":"Mục tiêu","through":14,"edited":true},"from":9,"dropped":true}"#).nextContext)
        #expect(read.note == .init(text: "Mục tiêu", through: 14, edited: true) && read.from == 9 && read.dropped)
        #expect(try snapshot(#","context":{"note":null,"from":null,"dropped":false}"#).nextContext?.note == nil)
    }

    // MARK: Live text from an offset

    private func page(_ text: String, from: Int, total: Int, epoch: Int = 0, revision: Int = 1, generation: Int = 1) throws -> CoreIPC.DiscoveryPreview {
        let fields: [String: Any] = ["thread": 1, "version": 3, "generation": generation, "revision": revision, "state": "answering",
                                     "text": text, "thinking": "", "from": from, "total": total, "epoch": epoch]
        return try RPC.decoder().decode(CoreIPC.DiscoveryPreview.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    @Test func aLongReplyArrivesInPieces() throws {
        var turn = LiveTurn(thread: 1, version: 3)
        #expect(turn.point == .init(from: 0, generation: 0, epoch: 0))
        turn.apply(try page("Xin ", from: 0, total: 9))
        #expect(turn.text == "Xin " && turn.hasMore)
        // The same revision goes on where the last piece ended.
        #expect(turn.point == .init(from: 4, generation: 1, epoch: 0))
        let continued = turn.apply(try page("chào", from: 4, total: 9))
        #expect(continued && turn.text == "Xin chào" && !turn.hasMore)
        // Nothing new.
        let repeated = turn.apply(try page("", from: 9, total: 9))
        #expect(!repeated)
        turn.apply(try page(" bạn", from: 9, total: 14, revision: 2))
        #expect(turn.text == "Xin chào bạn")
    }

    @Test func textThatChangedStartsOver() throws {
        var turn = LiveTurn(thread: 1, version: 3)
        turn.apply(try page("password=", from: 0, total: 9))
        turn.apply(try page("[ẩn]", from: 0, total: 6, epoch: 1, revision: 2))
        #expect(turn.text == "[ẩn]" && turn.point.epoch == 1)
        // A piece that does not follow what is shown is dropped, and the next read starts at 0.
        turn.apply(try page("sau", from: 40, total: 43, epoch: 1, revision: 3))
        #expect(turn.text.isEmpty && turn.point.from == 0 && turn.hasMore)
        turn.apply(try page("lượt mới", from: 0, total: 12, revision: 1, generation: 2))
        #expect(turn.text == "lượt mới")
    }

    // MARK: The Lead of a hand-over

    @Test func theConversationsCLILeadsOnlyThisHandover() {
        var lead = CoreIPC.Agent(name: "Lead", role: .lead, provider: .codex)
        lead.model = "sol"
        lead.effort = "high"
        lead.instructions = "Ngắn gọn"
        lead.fallbackClis = [.init(provider: .claude), .init(provider: .agy)]
        let team = [lead, CoreIPC.Agent(name: "Review", role: .reviewer, provider: .claude)]
        let led = team.led(by: .init(provider: .claude, model: "", effort: ""))
        #expect(led[0].provider == .claude && led[0].model == nil && led[0].effort == nil && led[0].instructions == "Ngắn gọn")
        #expect(led[0].fallbackClis == [.init(provider: .agy)])
        #expect(led[1] == team[1])
        let order = CoreIPC.HandoverOrder(design: .init(goal: "a", approach: "b", acceptance: "c"), preset: "P", team: led, workers: [],
                                          test: "t.js", teamLead: .conversation)
        #expect(order.teamLead == .conversation)
    }

    // MARK: Reading consent

    private func setting(_ json: String) throws -> CoreIPC.ProjectReadSetting {
        try RPC.decoder().decode(CoreIPC.ProjectReadSetting.self, from: Data(json.utf8))
    }

    @Test func oneAnswerCoversEveryCLI() throws {
        let any = try setting(#"{"allowed":true,"revision":1,"covers":"any","scope":"project"}"#)
        #expect(Runtime.allCases.allSatisfy { !any.needsAnswer(for: $0) })
        // An answer from before the change covers only the CLIs already used.
        let old = try setting(#"{"allowed":true,"revision":1,"covers":["claude"],"scope":"project"}"#)
        #expect(!old.needsAnswer(for: .claude) && old.needsAnswer(for: .codex))
        // "No" holds for every CLI, and is not asked again.
        #expect(!(try setting(#"{"allowed":false,"revision":2,"covers":["claude"],"scope":"project"}"#).needsAnswer(for: .codex)))
        #expect(try setting(#"{"allowed":false,"revision":0,"covers":"any","scope":"project"}"#).needsAnswer(for: .codex))
        // The answer for every project counts for a project without its own.
        #expect(!(try setting(#"{"allowed":true,"revision":0,"covers":"any","scope":"all","all":{"allowed":true,"revision":3}}"#).needsAnswer(for: .codex)))
        // A Core from before the change.
        let before = try setting(#"{"allowed":true,"revision":4}"#)
        #expect(!before.needsAnswer(for: .codex) && before.all == nil)
    }
}
