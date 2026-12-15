import Foundation
import Testing
@testable import OmniCore

struct StageTests {
    @Test func stagesRunInPipelineOrder() {
        #expect(Stage.allCases == [.think, .skill, .plan, .cook, .check, .fix, .accept, .ship])
    }

    @Test func onlyPlanAcceptAndShipStopForTheHuman() {
        #expect(Stage.allCases.filter(\.isHumanStop) == [.plan, .accept, .ship])
    }

    @Test func stageNumberIsOneBased() {
        #expect(Stage.cook.number == 4)
        #expect(Stage.ship.number == 8)
    }
}

struct SquadTaskTests {
    @Test func needsYouCoversInterruptedAndFailedReview() {
        #expect(TaskState.interrupted(reason: "503").needsYou)
        #expect(TaskState.reviewFailed.needsYou)
        #expect(TaskState.needsYou.needsYou)
        #expect(TaskState.running(step: "draft").needsYou == false)
    }

    @Test func runningIsOnlyTheRunningCase() {
        #expect(TaskState.running(step: "draft").isRunning)
        #expect(TaskState.waiting.isRunning == false)
    }

    @Test func newProposalsAreNeverApplied() {
        let proposal = Proposal(files: [FileChange(path: "src/a.ts", added: 3, removed: 1, diff: "+a")])
        #expect(proposal.applied == false)
    }

    @Test func taskRoundTripsThroughJSON() throws {
        let task = SquadTask(
            id: "T2", title: "Đề xuất UI nút Apple", role: "UI", runtime: .agy, model: "gemini-2.5-pro",
            attempt: 1, state: .interrupted(reason: "model unavailable"),
            scope: Scope(read: ["src/ui/login/**"], propose: ["src/ui/login/**"], denied: [".env*"]),
            filesRead: [], draft: nil
        )
        let data = try JSONEncoder().encode(task)
        #expect(try JSONDecoder().decode(SquadTask.self, from: data) == task)
    }
}
