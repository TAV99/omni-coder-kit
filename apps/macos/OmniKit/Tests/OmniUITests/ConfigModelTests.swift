import OmniCore
import OmniMock
import Testing
@testable import OmniUI

@MainActor
struct ConfigModelTests {
    static func config() -> ConfigModel {
        ConfigModel(preset: AtlasStore.squadWeb, providers: AtlasStore.providers,
                    skillNames: AtlasStore.skillNames, mcpNames: AtlasStore.mcpNames, pluginNames: AtlasStore.pluginNames)
    }

    @Test func teamComesFromThePresetInOrder() {
        let config = Self.config()
        #expect(config.team.map(\.role) == ["AI Lead", "Auth", "UI", "Reviewer"])
        #expect(config.team.map(\.kind) == [.lead, .worker, .worker, .reviewer])
        #expect(config.team.first?.model == "gpt")
    }

    @Test func changingTheLeadIsFlagged() {
        let config = Self.config()
        #expect(config.leadChanged == false)
        config.team[0].runtime = .claude
        #expect(config.leadChanged)
        config.saveTeam()
        #expect(config.leadChanged == false)
    }

    @Test func workerCountStaysWithinOneToFour() {
        let config = Self.config()
        #expect(config.canAddWorker)
        config.addWorker()
        config.addWorker()
        #expect(config.team.filter { $0.kind == .worker }.count == 4)
        #expect(config.canAddWorker == false)
        config.removeWorkers(named: ["Auth", "UI", config.team[3].role])
        #expect(config.team.filter { $0.kind == .worker }.count == 1)
        #expect(config.canRemoveWorker == false)
    }

    @Test func addingAnMCPServerOffersItToEveryRoleSwitchedOff() {
        let config = Self.config()
        config.addMCP(NewMCPServer(name: "linear", command: "npx linear-mcp", secret: "x"))
        #expect(config.mcpNames.last == "linear")
        #expect(config.permissions.roles.allSatisfy { $0.mcp["linear"] == MCPAccess.none })
        #expect(config.permissions.changes.isEmpty)
    }

    @Test func applyingPermissionsSendsTheChangesAndStartsAFreshDraft() async {
        let core = MockCore(scenario: .atlasMain, speed: .instant)
        let model = AppModel(core: core)
        model.startListening()
        await core.start()
        await AppModelTests.caughtUp(model, core)
        let config = Self.config()
        config.permissions.setSkill(role: "Auth", name: "impeccable", enabled: true)
        await config.applyPermissions(using: model)
        await AppModelTests.caughtUp(model, core)
        #expect(config.permissions.changes.isEmpty)
        #expect(config.permissions.original.roles[1].skills["impeccable"] == true)
        #expect(model.store.log.last?.text.contains("áp dụng từ lượt tiếp theo") == true)
        await core.finish()
    }
}
