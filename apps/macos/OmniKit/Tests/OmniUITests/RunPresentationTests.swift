import Foundation
import OmniCore
import OmniMock
import Testing
@testable import OmniUI

@MainActor
struct RunPresentationTests {
    @Test func groupsSplitWorkingWaitingAndDone() {
        let groups = TaskGroups([
            AtlasStore.t1(.running(step: "draft")),
            AtlasStore.t2(.interrupted(reason: "503")),
            AtlasStore.review(.waiting),
        ])
        #expect(groups.working.map(\.id) == ["T1", "T2"])
        #expect(groups.waiting.map(\.id) == ["R"])
        #expect(groups.done.isEmpty)
    }

    @Test(arguments: [
        ("claude-sonnet", "Claude Sonnet"), ("gemini-2.5-pro", "Gemini 2.5 Pro"),
        ("gemini-2.5-flash", "Gemini 2.5 Flash"), ("gpt", "GPT"),
    ])
    func modelNamesReadLikeProducts(id: String, name: String) {
        #expect(ModelName.display(id) == name)
    }

    @Test func retryOffersOtherModelsAndAPaidOptionThatIsOff() {
        let options = ModelChoice.options(for: AtlasStore.t2(.interrupted(reason: "503")))
        #expect(options.first?.model == "gemini-2.5-flash")
        #expect(options.contains { $0.model == "gemini-2.5-pro" && $0.isEnabled == false })
        #expect(options.filter(\.isEnabled).allSatisfy { $0.model != "gemini-2.5-pro" })
    }

    @Test func evidenceNeverClaimsApplyTestOrRelease() async {
        let (model, _) = await AppModelTests.model(.ship)
        let chain = EvidenceChain(model.store)
        #expect(chain.items.map(\.title) == ["Đề xuất", "Review độc lập", "Áp dụng vào repo", "Kiểm thử", "Phát hành"])
        #expect(chain.items.map(\.hasEvidence) == [true, true, false, false, false])
        #expect(chain.items[0].detail == "T1: 4 tệp, +182 −21 · T2: 2 tệp, +64 −8")
    }

    @Test func attentionFollowsWhatStillNeedsYou() async {
        let (planModel, _) = await AppModelTests.model(.atlasMain)
        #expect(planModel.currentAttention?.id == "plan")
        let (retryModel, _) = await AppModelTests.model(.retry)
        #expect(retryModel.currentAttention?.taskID == "T2")
        let (after, _) = await AppModelTests.model(.retry) { await $0.retry(taskID: "T2", model: "gemini-2.5-flash", from: .draft) }
        #expect(after.currentAttention?.taskID != "T2")
    }
}

@MainActor
struct RestartAttentionTests {
    @Test func restartAttentionIsTheOneShown() async {
        let (model, _) = await AppModelTests.model(.coreRestart)
        #expect(model.currentAttention?.taskID == "T1")
    }

    @Test func startingToListenTwiceKeepsOneListener() async {
        let core = MockCore(scenario: .atlasMain, speed: .instant)
        let model = AppModel(core: core)
        model.startListening()
        model.startListening()
        await core.start()
        await AppModelTests.caughtUp(model, core)
        #expect(model.store == (await core.store))
        await core.finish()
    }
}
