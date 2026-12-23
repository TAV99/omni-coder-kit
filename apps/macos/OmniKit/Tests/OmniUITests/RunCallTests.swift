import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// U2: what calls the person back, and when it stays quiet.
@MainActor
struct RunCallTests {
    private func gate(_ kind: String, version: Int = 1, task: String? = nil) throws -> CoreIPC.Gate {
        var fields: [String: Any] = ["kind": kind, "version": version]
        fields["task_id"] = task
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CoreIPC.Gate.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private func call(_ run: Int64 = 1, _ kind: RunCall.Kind = .plan, key: String = "a", quiet: Bool = false) -> RunCall {
        RunCall(run: run, project: "/tmp/shop", goal: "Thêm đăng nhập", kind: kind, key: key, isQuiet: quiet)
    }

    @Test func aRunCallsOnlyWhenItWaitsOrEnds() throws {
        #expect(RunCall.Kind(status: "running", gate: nil, asks: false, ship: nil) == nil)
        #expect(RunCall.Kind(status: "running", gate: try gate("plan"), asks: false, ship: nil) == .plan)
        #expect(RunCall.Kind(status: "running", gate: try gate("correction"), asks: false, ship: nil) == .correction)
        #expect(RunCall.Kind(status: "running", gate: try gate("recovery"), asks: false, ship: nil) == .recovery)
        #expect(RunCall.Kind(status: "running", gate: try gate("clarification"), asks: false, ship: nil) == .question)
        #expect(RunCall.Kind(status: "running", gate: nil, asks: true, ship: nil) == .question)
        #expect(RunCall.Kind(status: "failed", gate: nil, asks: false, ship: nil) == .failed)
        #expect(RunCall.Kind(status: "interrupted", gate: nil, asks: false, ship: nil) == .interrupted)
        // The person cancelled, rejected or accepted it, so there is no news.
        for status in ["cancelled", "rejected", "integrated"] {
            #expect(RunCall.Kind(status: status, gate: nil, asks: false, ship: nil) == nil)
        }
        #expect(RunCall.Kind(status: "awaiting_human", gate: nil, asks: false, ship: "pending_decision") == .result)
        #expect(RunCall.Kind(status: "awaiting_human", gate: nil, asks: false, ship: "ready") == nil)
        // A run with nothing to accept only finished.
        #expect(RunCall.Kind(status: "awaiting_human", gate: nil, asks: false, ship: nil) == .finished)
    }

    @Test func oneCallPerDecision() {
        let desk = FakeDesk(), center = RunCallCenter(desk: desk), window = NSObject()
        center.update(window, calls: [call()], inView: nil)
        center.update(window, calls: [call()], inView: nil)
        #expect(desk.posted == ["a"] && desk.badge == 1)
        // Another window on the same project knows the same run.
        let other = NSObject()
        center.update(other, calls: [call()], inView: nil)
        #expect(desk.posted == ["a"] && desk.badge == 1)
        // A changed plan is a new decision.
        center.update(window, calls: [call(key: "b")], inView: nil)
        center.update(other, calls: [call(key: "b")], inView: nil)
        #expect(desk.posted == ["a", "b"] && desk.badge == 1)
        center.update(window, calls: [], inView: nil)
        center.update(other, calls: [], inView: nil)
        #expect(desk.badge == 0 && desk.withdrawn.contains(1))
    }

    @Test func aRunOnScreenDoesNotInterrupt() {
        let desk = FakeDesk(), center = RunCallCenter(desk: desk), window = NSObject()
        center.update(window, calls: [call()], inView: 1)
        #expect(desk.posted.isEmpty && desk.badge == 1)
        // Leaving a decision that was already seen is not news.
        center.update(window, calls: [call()], inView: nil)
        #expect(desk.posted.isEmpty && desk.badge == 1)
        // Another run on screen does not hide this one.
        center.update(window, calls: [call(), call(2, .failed, key: "c")], inView: 1)
        #expect(desk.posted == ["c"] && desk.badge == 2)
    }

    @Test func anEndingLeavesTheBadgeOnceSeen() {
        let desk = FakeDesk(), center = RunCallCenter(desk: desk), window = NSObject()
        center.update(window, calls: [call(1, .failed)], inView: nil)
        #expect(desk.badge == 1)
        center.update(window, calls: [call(1, .failed)], inView: 1)
        #expect(desk.badge == 0)
        center.update(window, calls: [call(1, .failed)], inView: nil)
        #expect(desk.badge == 0 && desk.posted == ["a"])
        // A decision stays until it is made.
        center.update(window, calls: [call(2, .result, key: "r")], inView: 2)
        #expect(desk.badge == 1)
    }

    @Test func aResultFoundAtLaunchOnlyShowsOnTheBadge() {
        let desk = FakeDesk(), center = RunCallCenter(desk: desk), window = NSObject()
        center.update(window, calls: [call(1, .result, quiet: true)], inView: nil)
        #expect(desk.posted.isEmpty && desk.badge == 1)
    }

    @Test func aClosedWindowTakesItsCallsAway() {
        let desk = FakeDesk(), center = RunCallCenter(desk: desk), window = NSObject()
        center.update(window, calls: [call()], inView: nil)
        center.remove(window)
        #expect(desk.badge == 0 && desk.withdrawn == [1])
    }

    @Test func aWaitingRunSaysSoInTheSidebar() {
        let waits = [call(1, .plan), call(2, .failed)]
        #expect(RunStatus("running", waiting: waits.contains { $0.run == 1 && $0.kind.isDecision }) == RunStatus("awaiting_human"))
        #expect(RunStatus("running", waiting: false) == RunStatus("running"))
        // Only a run still at work can be mislabelled. An ending has its own word.
        #expect(RunStatus("failed", waiting: true) == RunStatus("failed"))
    }

    @Test func theTextSaysWhatIsNeededAndWhere() {
        let kinds: [RunCall.Kind] = [.plan, .correction, .recovery, .steering, .question, .result, .finished, .failed, .interrupted]
        #expect(Set(kinds.map(\.title)).count == kinds.count)
        let long = RunCall(run: 1, project: "/tmp/shop", goal: String(repeating: "dài ", count: 100), kind: .plan, key: "a")
        #expect(long.place == "shop" && long.body.count <= 80)
    }
}

@MainActor
final class FakeDesk: RunCallDesk {
    var posted: [String] = []
    var withdrawn: [Int64] = []
    var badge = 0

    func askPermission() {}
    func post(_ call: RunCall) { posted.append(call.key) }
    func withdraw(run: Int64) { withdrawn.append(run) }
    func showBadge(_ count: Int) { badge = count }
}
