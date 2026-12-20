import Foundation
@testable import OmniCore
import Testing
@testable import OmniUI

struct TeamTemplateTests {
    private func report(_ states: [String: String]) throws -> CoreIPC.CLIStatusReport {
        let rows = states.map { #"{"provider":"\#($0.key)","state":"\#($0.value)","version":"","worker_pin_eligible":false,"reason":"","sign_in_command":[]}"# }
        return try RPC.decoder().decode(CoreIPC.CLIStatusReport.self, from: Data(
            (#"{"has_checked":true,"checked_at":1,"rows":["# + rows.joined(separator: ",") + "]}").utf8))
    }

    /// Every template is a team Core accepts: one Lead, a worker, a reviewer, distinct valid names.
    @Test func everyTemplateIsAValidTeamShape() {
        #expect(TeamTemplate.all.count == 3)
        for template in TeamTemplate.all {
            let team = template.team(lead: nil)
            #expect(team.filter { $0.role == .lead }.count == 1)
            #expect(team.contains { $0.role == .worker })
            #expect(team.contains { $0.role == .reviewer })
            #expect(Set(team.map { $0.name.lowercased() }).count == team.count)
            #expect(team.allSatisfy { CoreTeamView.validName($0.name) })
            // Models start at each CLI's default; workers edit, so the editor asks for their files.
            #expect(team.allSatisfy { $0.model == nil && $0.effort == nil })
            #expect(team.filter { $0.role == .worker }.allSatisfy { $0.permission == .edit })
        }
    }

    @Test func codexLedTemplateKeepsItsRoles() throws {
        let team = try #require(TeamTemplate.all.first).team(lead: nil)
        #expect(team.map(\.provider) == [.codex, .claude, .codex])
        #expect(team.map(\.role) == [.lead, .worker, .reviewer])
    }

    /// Opened from a Lead conversation, the template keeps that Lead's model and effort,
    /// and a template led by another CLI says why it cannot be used.
    @Test func discoveryLeadIsKeptOrExplained() throws {
        let lead = CoreIPC.LeadRequirement(provider: .codex, model: "gpt-6.1-sol", effort: "high")
        let codexLed = try #require(TeamTemplate.all.first)
        let team = codexLed.team(lead: lead)
        #expect(team.contains { $0.keeps(lead) })
        #expect(codexLed.unavailable(lead: lead, status: nil) == nil)
        let claudeLed = try #require(TeamTemplate.all.first { $0.leadProvider == .claude })
        #expect(claudeLed.unavailable(lead: lead, status: nil) == "Lead của hội thoại dùng Codex CLI")
    }

    @Test func templatesNameTheCLIThatIsNotReady() throws {
        let status = try report(["codex": "ready", "claude": "signed_out", "agy": "not_installed"])
        let codexLed = try #require(TeamTemplate.all.first)
        #expect(codexLed.unavailable(lead: nil, status: status) == "Claude Code chưa đăng nhập")
        let solo = try #require(TeamTemplate.all.last)
        #expect(solo.unavailable(lead: nil, status: status) == nil)
        // Without a check (older Core or not run yet) nothing is blocked.
        #expect(codexLed.unavailable(lead: nil, status: nil) == nil)
    }
}
