import Foundation
import OmniCore
import OmniMock
import Testing
@testable import OmniUI

@MainActor
struct AppModelTests {
    /// Plays a scenario to its end and lets the model fold every event.
    static func model(_ scenario: ScenarioName, then act: (AppModel) async -> Void = { _ in }) async -> (AppModel, MockCore) {
        let core = MockCore(scenario: scenario, speed: .instant)
        let model = AppModel(core: core)
        let listening = Task { await model.listen() }
        await core.start()
        await caughtUp(model, core)
        await act(model)
        await caughtUp(model, core)
        await core.finish()
        await listening.value
        return (model, core)
    }

    /// Waits until the mock has nothing left to play and the model has folded everything it sent.
    static func caughtUp(_ model: AppModel, _ core: MockCore) async {
        await core.idle()
        for _ in 0..<10_000 where model.store != (await core.store) {
            await Task.yield()
        }
    }

    @Test func foldsTheScenarioIntoTheStore() async {
        let (model, _) = await Self.model(.atlasMain)
        #expect(model.run?.stage == .plan)
        #expect(model.tasks.map(\.id) == ["T1", "T2", "R"])
    }

    @Test func approvingRunsThroughTheCore() async {
        let (model, _) = await Self.model(.atlasMain) { await $0.approvePlan() }
        #expect(model.run?.stage == .cook)
        #expect(model.commandError == nil)
        #expect(model.needsYou.map(\.id) == ["T2"])
    }

    @Test func aRefusedCommandShowsAnErrorAndChangesNothing() async {
        let (model, _) = await Self.model(.retry) { await $0.retry(taskID: "T1", model: "claude-sonnet", from: .draft) }
        #expect(model.commandError != nil)
        #expect(model.store.tasks["T1"]?.attempt == 1)
    }

    @Test func notConnectedHasItsOwnMessage() {
        #expect(AppModel.message(for: CoreError.notConnected) == "Chưa kết nối với Core. Lệnh chưa được gửi.")
    }
}
