import Foundation
import OmniCore
import Testing
@testable import OmniMock

struct MockCoreLaterStageTests {
    let started = MockCoreTests.started

    @Test func oneCorrectionPassesAndStopsAtAccept() async throws {
        let core = await started(.reviewFail, true)
        try await core.sendCorrection(taskID: "T1", findingIDs: ["F1", "F2"], note: "Giữ nguyên tên hàm cũ")
        await core.idle()
        let store = await core.store
        #expect(store.reviews["T1"]?.verdict == .pass)
        #expect(store.reviews["T1"]?.correctionAttempt == 1)
        #expect(store.runs[AtlasStore.runID]?.stage == .accept)
    }

    @Test func aThirdCorrectionIsRefused() async throws {
        let core = await started(.reviewFail, false)
        for _ in 1...Review.correctionLimit {
            try await core.sendCorrection(taskID: "T1", findingIDs: ["F1"], note: "")
            await core.idle()
        }
        #expect(await core.store.reviews["T1"]?.correctionsExhausted == true)
        await #expect(throws: CoreError.self) {
            try await core.sendCorrection(taskID: "T1", findingIDs: ["F1"], note: "")
        }
    }

    @Test func coreRestartInterruptsT1AndStartsNothing() async throws {
        let core = await started(.coreRestart, true)
        let store = await core.store
        #expect(store.tasks["T1"]?.state == .interrupted(reason: RunStore.restartReason))
        #expect(store.tasks.values.contains { $0.state.isRunning } == false)
        #expect(store.connection == .connected)
    }

    @Test func retryFromScratchDropsTheDraft() async throws {
        let core = await started(.coreRestart, true)
        try await core.retryTask(taskID: "T1", model: "claude-sonnet", from: .scratch)
        let store = await core.store
        #expect(store.tasks["T1"]?.attempt == 2)
        #expect(store.tasks["T1"]?.filesRead == [])
    }

    @Test func offlineReconnectsThreeTimesThenConnects() async {
        let core = MockCore(scenario: .offline, speed: .instant)
        let events = core.events
        await core.start()
        await core.idle()
        await core.finish()
        var states: [ConnectionState] = []
        for await event in events {
            if case .connection(let state) = event.payload { states.append(state) }
        }
        let attempts = states.compactMap { state -> Int? in
            if case .reconnecting(let attempt, _) = state { attempt } else { nil }
        }
        #expect(attempts == [1, 2, 3])
        #expect(states.last == .connected)
    }

    @Test func commandsFailWhileNotConnected() async {
        let core = await started(.atlasMain, true)
        await core.inject(.connection(state: .offline(reason: "socket closed")))
        await #expect(throws: CoreError.notConnected) {
            try await core.approvePlan(runID: AtlasStore.runID)
        }
    }

    @Test func acceptingBothProposalsMovesToShipAndExportsAPatch() async throws {
        let core = await started(.ship, true)
        let url = FileManager.default.temporaryDirectory.appending(path: "omni-\(UUID().uuidString).patch")
        defer { try? FileManager.default.removeItem(at: url) }

        await #expect(throws: CoreError.self) {
            try await core.exportPatch(runID: AtlasStore.runID, to: url)
        }
        try await core.acceptProposal(taskID: "T1")
        try await core.acceptProposal(taskID: "T2")
        #expect(await core.store.runs[AtlasStore.runID]?.stage == .ship)

        try await core.exportPatch(runID: AtlasStore.runID, to: url)
        let patch = try String(contentsOf: url, encoding: .utf8)
        #expect(patch.contains("+++ b/src/auth/providers/apple.ts"))
        #expect(patch.contains("+++ b/src/ui/login/AppleButton.tsx"))
    }
}
