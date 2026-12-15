import OmniCore
import OmniMock
import Testing
@testable import OmniUI

struct TurnStepsTests {
    @Test func readingMarksOnlyTheFirstStepRunning() {
        let steps = TurnSteps(AtlasStore.t1(.running(step: "read"))).steps
        #expect(steps.map(\.state) == [.running, .todo, .todo, .todo])
    }

    @Test func draftingHasContextAndSkillsDone() {
        let steps = TurnSteps(AtlasStore.t1(.running(step: "draft"))).steps
        #expect(steps.map(\.state) == [.done, .done, .running, .todo])
        #expect(steps[0].detail == "6 tệp")
    }

    @Test func aProposalCompletesTheTurn() {
        #expect(TurnSteps(AtlasStore.t1(.proposed)).steps.allSatisfy { $0.state == .done })
    }

    @Test func correctionDefaultsToMustFixFindings() {
        let review = AtlasStore.failedReview(attempt: 0)
        let draft = CorrectionDraft(review: review)
        #expect(draft.selected == ["F1", "F2"])
        #expect(draft.attemptNumber == 1)
        #expect(draft.canSend)
    }

    @Test func correctionLimitBlocksSending() {
        let draft = CorrectionDraft(review: AtlasStore.failedReview(attempt: 2))
        #expect(draft.canSend == false)
    }
}
