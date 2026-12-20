import Foundation
@testable import OmniCore
import Testing
@testable import OmniUI

struct StageLineTests {
    @Test func marksStagesBeforeAsDoneAndAfterAsTodo() {
        let line = StageProgress(current: .cook)
        #expect(line.marks.map(\.state) == [.done, .done, .current, .todo, .todo, .todo])
    }

    @Test func humanStopsUseThePersonGlyph() {
        let line = StageProgress(current: .cook)
        #expect(line.marks.filter(\.isHumanStop).map(\.stage) == [.plan, .review, .ship])
    }

    @Test func summaryNamesStepAndNext() {
        #expect(StageProgress(current: .cook).summary == "bước 3 trên 6 · tiếp theo Check")
        #expect(StageProgress(current: .ship).summary == "bước 6 trên 6")
    }

    @Test func accessibilityLabelReadsAsOneSentence() {
        #expect(StageProgress(current: .plan).accessibilityLabel == "Giai đoạn Plan, bước 2 trên 6, chờ bạn quyết định")
    }

    /// Core's eight run stages fold into the six Omni SDLC steps.
    @Test func runStagesFoldIntoOfficeSteps() {
        let folded = Stage.allCases.map { OfficeStage($0) }
        #expect(folded == [.think, .plan, .plan, .cook, .check, .cook, .review, .ship])
        #expect(StageProgress(run: .accept).current == .review)
    }

    @Test func discoveryThreadsSitBeforeTheRun() throws {
        func snapshot(_ extra: String) throws -> CoreIPC.DiscoverySnapshot {
            try RPC.decoder().decode(CoreIPC.DiscoverySnapshot.self, from: Data(
                (#"{"thread":1,"project":"/p","provider":"codex","model":"","version":1,"pending":false,"has_chat":true,"approved":false,"entries":[]"# + extra + "}").utf8))
        }
        let design = #","design":{"goal":"g","approach":"a","acceptance":"c","digest":"d"}"#
        #expect(OfficeStage.discovery(try snapshot("")) == .think)
        #expect(OfficeStage.discovery(try snapshot(design)) == .plan)
        #expect(OfficeStage.discovery(try snapshot(design + #","run_id":7"#)) == .cook)
    }
}
