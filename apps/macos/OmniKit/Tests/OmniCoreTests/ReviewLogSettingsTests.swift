import Foundation
import Testing
@testable import OmniCore

struct ReviewTests {
    @Test func correctionIsLimitedToTwoAttempts() {
        #expect(Review.correctionLimit == 2)
        let review = Review(taskID: "T1", verdict: .fail, findings: [], correctionAttempt: 2)
        #expect(review.correctionsExhausted)
        #expect(Review(taskID: "T1", verdict: .fail, findings: [], correctionAttempt: 1).correctionsExhausted == false)
    }

    @Test func mustFixFindingsAreSeparatedFromSuggestions() {
        let review = Review(taskID: "T1", verdict: .fail, findings: [
            Finding(id: "F1", severity: .mustFix, title: "Thiếu nonce", path: "src/auth/providers/apple.ts", line: 58),
            Finding(id: "F2", severity: .suggestion, title: "Tách hằng số", path: "src/auth/providers/apple.ts", line: 12),
        ], correctionAttempt: 0)
        #expect(review.mustFix.map(\.id) == ["F1"])
    }
}

struct SettingsTests {
    @Test func unknownQuotaStaysUnknown() throws {
        let status = ProviderStatus(runtime: .claude, installed: true, authenticated: true, modelsAvailable: 2, modelsTotal: 2, paidAPIEnabled: false, quota: .unknown)
        let decoded = try JSONDecoder().decode(ProviderStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded.quota == .unknown)
    }

    @Test func requiredMCPCannotBeTurnedOff() {
        #expect(MCPAccess.required.isLocked)
        #expect(MCPAccess.readOnly.isLocked == false)
    }

    @Test func pluginsOnlyAttachToClaudeCode() {
        #expect(RolePermissions.supportsPlugins(on: .claude))
        #expect(RolePermissions.supportsPlugins(on: .codex) == false)
        #expect(RolePermissions.supportsPlugins(on: .agy) == false)
    }
}

struct LogEntryTests {
    @Test func logEntryRoundTrips() throws {
        let entry = LogEntry(seq: 7, at: Date(timeIntervalSince1970: 0), actor: .role(name: "UI"), kind: .error, text: "503", raw: "status: 503")
        #expect(try JSONDecoder().decode(LogEntry.self, from: JSONEncoder().encode(entry)) == entry)
    }
}
