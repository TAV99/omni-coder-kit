import OmniCore
import Testing
@testable import OmniUI

struct StageLineTests {
    @Test func marksStagesBeforeAsDoneAndAfterAsTodo() {
        let line = StageProgress(current: .cook)
        #expect(line.marks.map(\.state) == [.done, .done, .done, .current, .todo, .todo, .todo, .todo])
    }

    @Test func humanStopsUseThePersonGlyph() {
        let line = StageProgress(current: .cook)
        #expect(line.marks.filter(\.isHumanStop).map(\.stage) == [.plan, .accept, .ship])
    }

    @Test func summaryNamesStepAndNext() {
        #expect(StageProgress(current: .cook).summary == "bước 4 trên 8 · tiếp theo Check")
        #expect(StageProgress(current: .ship).summary == "bước 8 trên 8")
    }

    @Test func accessibilityLabelReadsAsOneSentence() {
        #expect(StageProgress(current: .plan).accessibilityLabel == "Giai đoạn Plan, bước 3 trên 8, chờ bạn quyết định")
    }
}
