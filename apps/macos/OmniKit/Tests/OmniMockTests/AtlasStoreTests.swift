import OmniCore
import Testing
@testable import OmniMock

struct AtlasStoreTests {
    @Test func presetHasOneLeadTwoWorkersAndAReviewer() {
        #expect(AtlasStore.squadWeb.roles.map(\.role) == ["AI Lead", "Auth", "UI", "Reviewer"])
    }

    @Test func everyRoleListsEverySkillAndServer() {
        for role in AtlasStore.squadWeb.roles {
            #expect(role.skills.count == 9)
            #expect(role.mcp.count == 4)
            #expect(role.mcp["omni_dual"] == .required)
        }
    }

    @Test func pluginsOnlyOnClaudeCodeRoles() {
        for role in AtlasStore.squadWeb.roles where role.plugins.isEmpty == false {
            #expect(RolePermissions.supportsPlugins(on: role.runtime))
        }
    }

    @Test func quotaIsNeverGuessedAndPaidAPIIsOff() {
        #expect(AtlasStore.providers.allSatisfy { $0.quota == .unknown && $0.paidAPIEnabled == false })
    }

    @Test func proposalsAreNotApplied() {
        #expect(AtlasStore.t1Proposal.applied == false)
        #expect(AtlasStore.t2Proposal.applied == false)
    }

    @Test func proposedFilesStayInsideTheTaskScope() {
        #expect(AtlasStore.t1Proposal.files.allSatisfy { $0.path.hasPrefix("src/auth/") })
        #expect(AtlasStore.t2Proposal.files.allSatisfy { $0.path.hasPrefix("src/ui/login/") })
    }

    @Test func failedReviewHasTwoMustFixFindings() {
        #expect(AtlasStore.failedReview(attempt: 0).mustFix.count == 2)
    }
}
