import Foundation
@testable import OmniCore
import Testing
@testable import OmniUI

/// Offline presentation checks for Lead P2 controls and P8 question validation.
@MainActor
@Suite struct DiscoveryPresentationTests {
    @Test func welcomeDefaultsToAuthenticatedCLILead() {
        let none = [
            ProviderStatus(runtime: .codex, installed: false, authenticated: false,
                           modelsAvailable: 0, modelsTotal: 1, paidAPIEnabled: false, quota: .unknown),
            ProviderStatus(runtime: .claude, installed: true, authenticated: false,
                           modelsAvailable: 1, modelsTotal: 1, paidAPIEnabled: false, quota: .unknown),
        ]
        #expect(WelcomeView.defaultLead(from: none) == .claude)

        let authed = [
            ProviderStatus(runtime: .codex, installed: true, authenticated: false,
                           modelsAvailable: 1, modelsTotal: 1, paidAPIEnabled: false, quota: .unknown),
            ProviderStatus(runtime: .agy, installed: true, authenticated: true,
                           modelsAvailable: 2, modelsTotal: 2, paidAPIEnabled: false, quota: .unknown),
        ]
        #expect(WelcomeView.defaultLead(from: authed) == .agy)
        #expect(WelcomeView.defaultLead(from: []) == .codex)
    }

    @Test func localizedStateAndFailureLabelsCoverAllDiscoveryCauses() {
        let states = ["pending", "done", "cancelled", "failed", "interrupted", "unknown_future"]
        let rendered = states.map(DiscoveryText.state)
        #expect(Set(rendered).count == states.count)
        #expect(DiscoveryText.state("interrupted").contains("không tự chạy lại"))
        #expect(DiscoveryText.state("unknown_future").contains("chỉ đọc"))

        #expect(DiscoveryText.failure("quota").contains("hạn mức"))
        #expect(DiscoveryText.failure("auth_required").contains("đăng nhập"))
        #expect(DiscoveryText.failure("invalid_proposal").contains("không hợp lệ"))
        #expect(DiscoveryText.failure("timeout").contains("thời gian"))
        #expect(DiscoveryText.failure("missing_cli").contains("CLI"))
        #expect(DiscoveryText.failure("model_unavailable").contains("Model"))
    }

    @Test func questionDraftSupportsRequiredOptionalSingleMultipleAndText() throws {
        let raw = #"""
        [
          {"id":"req_single","type":"single","label":"Auth","required":true,"allow_other":true,
           "choices":[{"id":"email","label":"Email","recommended":true},{"id":"apple","label":"Apple","recommended":false}]},
          {"id":"opt_single","type":"single","label":"Optional","required":false,"allow_other":false,
           "choices":[{"id":"a","label":"A","recommended":false},{"id":"b","label":"B","recommended":false}]},
          {"id":"multi","type":"multiple","label":"Platforms","required":true,"allow_other":true,
           "choices":[{"id":"mac","label":"macOS","recommended":false},{"id":"ios","label":"iOS","recommended":false}]},
          {"id":"note","type":"text","label":"Notes","required":false}
        ]
        """#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let questions = try decoder.decode([CoreIPC.Question].self, from: Data(raw.utf8))

        var draft = QuestionDraft()
        // Required single and multiple missing.
        #expect(draft.problems(for: questions).count == 2)

        // Fill required fields; omit both optional questions.
        draft.other["req_single"] = "Passkey"
        draft.selected["multi"] = ["ios", "mac"]
        #expect(draft.problems(for: questions).isEmpty)

        let answers = draft.answers(for: questions)
        #expect(answers.map(\.id) == ["req_single", "multi"])
        #expect(answers[0].other == "Passkey" && answers[0].selected == [])
        // Declared choice order preserved.
        #expect(answers[1].selected == ["mac", "ios"])
    }

    @Test func aFailedTurnNamesTheCauseAndTheNextStep() throws {
        func entry(_ output: String) throws -> CoreIPC.DiscoveryEntry {
            try RPC.decoder().decode(CoreIPC.DiscoveryEntry.self, from: Data(
                #"{"version":1,"op":"send","input":{"text":"hi"},"output":\#(output),"state":"failed","at":1,"run_id":null}"#.utf8))
        }
        let denied = LiveText.failure(try entry(#"{"reason":"access_denied","exit":{"code":1,"api_status":403}}"#), lead: "Claude Code")
        #expect(denied.contains("Claude Code") && denied.contains("Mã lỗi 403") && !denied.contains("thoát"))
        let crashed = LiveText.failure(try entry(#"{"reason":"provider_error","exit":{"code":2,"api_status":null}}"#), lead: "Claude Code")
        #expect(crashed.contains("CLI thoát với mã 2"))
        #expect(!LiveText.failure(try entry(#"{"reason":"timeout"}"#), lead: "AGY").contains("mã"))
        #expect(LiveText.needsCLICheck("access_denied") && !LiveText.needsCLICheck("overloaded") && !LiveText.needsCLICheck(nil))
    }

    @Test func thinkingTimeReadsNaturally() {
        #expect(LiveText.thought(6) == "Đã suy nghĩ 6 giây")
        #expect(LiveText.thought(75) == "Đã suy nghĩ 1 phút 15 giây")
    }

    /// Something on screen always says that work goes on, also while Core holds back the first characters.
    @Test func aRunningTurnNeverLooksIdle() throws {
        func status(_ state: String, text: String = "", thinking: String = "") throws -> String? {
            let json = try JSONSerialization.data(withJSONObject: ["thread": 1, "version": 1, "generation": 1, "revision": 1,
                                                                   "state": state, "text": text, "thinking": thinking])
            var live = LiveTurn(thread: 1, version: 1)
            live.apply(try RPC.decoder().decode(CoreIPC.DiscoveryPreview.self, from: json))
            return LiveText.status(live)
        }
        #expect(try status("answering", thinking: "Xem") == "Đang trả lời…")
        #expect(try status("answering", text: "Xin") == nil)
        #expect(try status("thinking", thinking: "Xem") == nil)
        #expect(LiveText.status(nil) == "Đang trả lời…")
    }
}
