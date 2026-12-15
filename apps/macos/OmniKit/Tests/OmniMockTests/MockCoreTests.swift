import Foundation
import OmniCore
import Testing
@testable import OmniMock

struct MockCoreTests {
    static func started(_ scenario: ScenarioName, correctionPasses: Bool = true) async -> MockCore {
        let core = MockCore(scenario: scenario, speed: .instant, correctionPasses: correctionPasses)
        await core.start()
        await core.idle()
        return core
    }

    @Test func atlasMainWaitsForPlanApproval() async {
        let core = await Self.started(.atlasMain)
        let store = await core.store
        #expect(store.runs[AtlasStore.runID]?.stage == .plan)
        #expect(store.tasks.values.allSatisfy { $0.state == .waiting })
    }

    @Test func approvingThePlanRunsUntilT2StopsOnA503() async throws {
        let core = await Self.started(.atlasMain)
        try await core.approvePlan(runID: AtlasStore.runID)
        await core.idle()
        let store = await core.store
        #expect(store.runs[AtlasStore.runID]?.stage == .cook)
        #expect(store.tasks["T2"]?.state == .interrupted(reason: "model unavailable"))
        #expect(store.tasks["T1"]?.state == .proposed)
        #expect(store.attentions.contains { $0.taskID == "T2" })
    }

    @Test func approvingTwiceIsRefused() async throws {
        let core = await Self.started(.atlasMain)
        try await core.approvePlan(runID: AtlasStore.runID)
        await #expect(throws: CoreError.self) {
            try await core.approvePlan(runID: AtlasStore.runID)
        }
    }

    @Test func nothingRetriesOnItsOwn() async {
        let core = await Self.started(.retry)
        let store = await core.store
        #expect(store.tasks["T2"]?.attempt == 1)
        #expect(store.tasks["T2"]?.state == .interrupted(reason: "model unavailable"))
    }

    @Test func explicitRetryStartsAttemptTwoAndLeadsToReview() async throws {
        let core = await Self.started(.retry)
        try await core.retryTask(taskID: "T2", model: "gemini-2.5-flash", from: .draft)
        await core.idle()
        let store = await core.store
        #expect(store.tasks["T2"]?.attempt == 2)
        #expect(store.tasks["T2"]?.model == "gemini-2.5-flash")
        #expect(store.reviews["T1"]?.verdict == .fail)
        #expect(store.tasks["T1"]?.state == .reviewFailed)
    }

    @Test func retryingATaskThatDidNotStopIsRefused() async {
        let core = await Self.started(.retry)
        await #expect(throws: CoreError.self) {
            try await core.retryTask(taskID: "T1", model: "claude-sonnet", from: .draft)
        }
        await #expect(throws: CoreError.unknownTask("T9")) {
            try await core.retryTask(taskID: "T9", model: "x", from: .draft)
        }
    }

    @Test func helperProposalsAreNeverApplied() async throws {
        let core = await Self.started(.ship)
        let store = await core.store
        #expect(store.tasks.values.compactMap(\.draft).allSatisfy { $0.applied == false })
    }
}
