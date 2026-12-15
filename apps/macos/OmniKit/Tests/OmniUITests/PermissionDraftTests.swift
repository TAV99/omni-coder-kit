import OmniCore
import OmniMock
import Testing
@testable import OmniUI

struct PermissionDraftTests {
    @Test func untouchedDraftHasNoChanges() {
        let draft = PermissionDraft(AtlasStore.squadWeb)
        #expect(draft.changes.isEmpty)
        #expect(draft.isChanged(role: "Auth", mcp: "github") == false)
    }

    @Test func editsBecomeChangesAndRememberThePreviousValue() {
        var draft = PermissionDraft(AtlasStore.squadWeb)
        draft.setSkill(role: "Auth", name: "impeccable", enabled: true)
        draft.setMCP(role: "Auth", server: "github", access: .read)
        draft.setPlugin(role: "Auth", name: "superpowers", enabled: true)
        #expect(draft.changes == [
            .skill(role: "Auth", name: "impeccable", enabled: true),
            .mcp(role: "Auth", server: "github", access: .read),
            .plugin(role: "Auth", name: "superpowers", enabled: true),
        ])
        #expect(draft.isChanged(role: "Auth", mcp: "github"))
        #expect(draft.previous(role: "Auth", mcp: "github") == MCPAccess.none)
    }

    @Test func settingTheOriginalValueBackClearsTheChange() {
        var draft = PermissionDraft(AtlasStore.squadWeb)
        draft.setSkill(role: "UI", name: "om-cook", enabled: false)
        draft.setSkill(role: "UI", name: "om-cook", enabled: true)
        #expect(draft.changes.isEmpty)
    }

    @Test func lockedAndUnsupportedServersCannotChange() {
        var draft = PermissionDraft(AtlasStore.squadWeb)
        draft.setMCP(role: "AI Lead", server: "omni_dual", access: .none)
        draft.setMCP(role: "UI", server: "playwright", access: .write)
        #expect(draft.changes.isEmpty)
    }

    @Test func pluginsOnlyApplyToClaudeCode() {
        let draft = PermissionDraft(AtlasStore.squadWeb)
        #expect(draft.pluginSupported(role: "Auth"))
        #expect(draft.pluginSupported(role: "UI") == false)
    }

    @Test func accessChoicesFollowTheServer() {
        #expect(MCPAccess.choices(original: .readOnly) == [.none, .readOnly])
        #expect(MCPAccess.choices(original: .none) == [.none, .read, .write])
        #expect(MCPAccess.unsupported.title == "—")
        #expect(MCPAccess.write.title == "Đọc và ghi")
    }

    @Test func usageListsTheRolesThatHaveAnItem() {
        let draft = PermissionDraft(AtlasStore.squadWeb)
        #expect(draft.roles(usingSkill: "impeccable") == ["UI", "Reviewer"])
        #expect(draft.roles(usingMCP: "github") == ["AI Lead", "Reviewer"])
    }

    @Test func newMCPServerNeedsANameAndACommand() {
        #expect(NewMCPServer(name: "", command: "npx x").isValid == false)
        #expect(NewMCPServer(name: "linear", command: "  ").isValid == false)
        #expect(NewMCPServer(name: "linear", command: "npx linear-mcp").isValid)
        #expect(NewMCPServer(name: "context7", command: "npx c7").isValid(existing: AtlasStore.mcpNames) == false)
    }
}
