import AppKit
import OmniCore
import Testing
@testable import OmniUI

struct TaskStatusTests {
    static let states: [TaskState] = [
        .waiting, .running(step: "read"), .running(step: "draft"), .running(step: "fix"),
        .interrupted(reason: "x"), .needsYou, .proposed, .reviewPassed, .reviewFailed,
        .accepted, .rejected, .cancelled,
    ]

    @Test(arguments: states)
    func everyStateHasAWordAndARealSymbol(state: TaskState) {
        let status = TaskStatus(state)
        #expect(status.title.isEmpty == false)
        #expect(NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil) != nil)
    }

    @Test(arguments: states)
    func orangeOnlyWhenThePersonIsNeeded(state: TaskState) {
        #expect((TaskStatus(state).tone == .attention) == state.needsYou)
    }

    @Test func evidenceIsGreenAndActiveIsBlue() {
        #expect(TaskStatus(.reviewPassed).tone == .evidence)
        #expect(TaskStatus(.running(step: "draft")).tone == .active)
        #expect(TaskStatus(.waiting).tone == .neutral)
    }

    @Test func runningWordsFollowTheStep() {
        #expect(TaskStatus(.running(step: "read")).title == "Đang đọc")
        #expect(TaskStatus(.running(step: "draft")).title == "Đang viết")
        #expect(TaskStatus(.running(step: "fix")).title == "Đang sửa")
    }
}
