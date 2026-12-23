import Testing
@testable import OmniUI

struct ScrollFollowTests {
    private func place(_ offset: Double, _ content: Double, _ container: Double = 500) -> ScrollFollow.Place {
        .init(offset: offset, content: content, container: container)
    }

    @Test func growingTextStaysInView() {
        var follow = ScrollFollow()
        let asked = follow.moved(from: place(500, 1000), to: place(500, 1100))
        #expect(asked && follow.isOn)
        // The scroll it asked for arrives at the end and asks for nothing more.
        let again = follow.moved(from: place(500, 1100), to: place(600, 1100))
        #expect(!again && follow.isOn)
    }

    @Test func scrollingUpStopsUntilThePersonReturns() {
        var follow = ScrollFollow()
        _ = follow.moved(from: place(600, 1100), to: place(300, 1100))
        #expect(!follow.isOn)
        let pulled = follow.moved(from: place(300, 1100), to: place(300, 1400))
        #expect(!pulled && !follow.isOn)
        _ = follow.moved(from: place(300, 1400), to: place(900, 1400))
        #expect(follow.isOn)
    }

    /// The reasoning folds when the reply starts: the text gets shorter and the offset moves back by itself.
    @Test func aFoldingRowIsNotScrollingUp() {
        var follow = ScrollFollow()
        _ = follow.moved(from: place(600, 1100), to: place(300, 960))
        #expect(follow.isOn)
    }

    @Test func aShorterWindowKeepsTheEnd() {
        var follow = ScrollFollow()
        let asked = follow.moved(from: place(600, 1100), to: place(600, 1100, 300))
        #expect(asked)
    }

    @Test func aNewMessageFollowsAgain() {
        var follow = ScrollFollow()
        _ = follow.moved(from: place(600, 1100), to: place(100, 1100))
        follow.restart()
        #expect(follow.isOn)
    }
}
