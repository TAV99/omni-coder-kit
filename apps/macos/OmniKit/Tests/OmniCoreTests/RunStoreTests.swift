import Foundation
import Testing
@testable import OmniCore

struct RunStoreTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func task(_ id: String, _ state: TaskState) -> SquadTask {
        SquadTask(id: id, title: id, role: "Auth", runtime: .claude, model: "m", attempt: 1, state: state, scope: Scope(read: [], propose: [], denied: []), filesRead: [], draft: nil)
    }

    static func event(_ seq: UInt64, _ payload: CoreEvent.Payload) -> CoreEvent {
        CoreEvent(seq: seq, at: t0.addingTimeInterval(Double(seq)), payload: payload)
    }

    static func log(_ seq: UInt64, _ text: String) -> CoreEvent {
        event(seq, .log(entry: LogEntry(seq: seq, at: t0, actor: .omni, kind: .note, text: text)))
    }

    @Test func foldsTaskUpdatesByID() {
        var store = RunStore()
        store.apply(Self.event(1, .taskUpdated(task: Self.task("T1", .waiting))))
        store.apply(Self.event(2, .taskUpdated(task: Self.task("T1", .running(step: "draft")))))
        #expect(store.tasks["T1"]?.state == .running(step: "draft"))
        #expect(store.tasks.count == 1)
    }

    @Test func dropsDuplicateAndOlderSequenceNumbers() {
        var store = RunStore()
        let accepted = [
            store.apply(Self.log(1, "a")),
            store.apply(Self.log(2, "b")),
            store.apply(Self.log(2, "b again")),
            store.apply(Self.log(1, "late")),
        ]
        #expect(accepted == [true, true, false, false])
        #expect(store.log.map(\.text) == ["a", "b"])
    }

    @Test func countsGapsWithoutReordering() {
        var store = RunStore()
        store.apply(Self.log(1, "a"))
        store.apply(Self.log(4, "d"))
        #expect(store.missedEvents == 2)
        #expect(store.log.map(\.text) == ["a", "d"])
    }

    @Test func reconnectingFreezesAtSnapshotTimeAndConnectedThaws() {
        var store = RunStore()
        store.apply(Self.event(1, .connection(state: .reconnecting(attempt: 1, snapshotAt: Self.t0))))
        #expect(store.frozenAt == Self.t0)
        #expect(store.connection.acceptsCommands == false)
        store.apply(Self.event(2, .connection(state: .connected)))
        #expect(store.frozenAt == nil)
    }

    @Test func offlineKeepsTheEarlierSnapshotTime() {
        var store = RunStore()
        store.apply(Self.event(1, .connection(state: .reconnecting(attempt: 3, snapshotAt: Self.t0))))
        store.apply(Self.event(2, .connection(state: .offline(reason: "gone"))))
        #expect(store.frozenAt == Self.t0)
    }

    @Test func coreRestartInterruptsListedTasksAndStartsNothing() {
        var store = RunStore()
        store.apply(Self.event(10, .taskUpdated(task: Self.task("T1", .running(step: "draft")))))
        store.apply(Self.event(11, .taskUpdated(task: Self.task("T2", .waiting))))
        store.apply(Self.event(1, .coreRestarted(at: Self.t0, interruptedTaskIDs: ["T1"])))
        #expect(store.tasks["T1"]?.state == .interrupted(reason: RunStore.restartReason))
        #expect(store.tasks["T2"]?.state == .waiting)
        // A restarted Core numbers events from its restart event.
        let acceptedAfterRestart = store.apply(Self.log(2, "after restart"))
        #expect(acceptedAfterRestart)
    }

    @Test func keepsLatestReviewPerTaskAndAttentionsByID() {
        var store = RunStore()
        store.apply(Self.event(1, .reviewFinished(review: Review(taskID: "T1", verdict: .fail, findings: [], correctionAttempt: 0))))
        store.apply(Self.event(2, .reviewFinished(review: Review(taskID: "T1", verdict: .pass, findings: [], correctionAttempt: 1))))
        store.apply(Self.event(3, .attention(attention: Attention(id: "A1", taskID: "T2", title: "x", detail: "y"))))
        store.apply(Self.event(4, .attention(attention: Attention(id: "A1", taskID: "T2", title: "x2", detail: "y"))))
        #expect(store.reviews["T1"]?.verdict == .pass)
        #expect(store.attentions.map(\.title) == ["x2"])
    }
}
