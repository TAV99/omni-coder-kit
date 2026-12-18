import Foundation
import OmniCore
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
}
