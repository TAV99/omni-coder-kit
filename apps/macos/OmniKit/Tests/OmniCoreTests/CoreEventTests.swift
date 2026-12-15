import Foundation
import Testing
@testable import OmniCore

struct CoreEventTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)
    static let task = SquadTask(id: "T1", title: "Đề xuất thay đổi xác thực", role: "Auth", runtime: .claude, model: "claude-sonnet", attempt: 1, state: .waiting, scope: Scope(read: [], propose: [], denied: []), filesRead: [], draft: nil)
    static let run = Run(id: "R1", projectID: "atlas", goal: "Thêm đăng nhập bằng Apple", mode: .real, stage: .cook, planVersion: 2, startedAt: at, taskIDs: ["T1"])

    static let payloads: [CoreEvent.Payload] = [
        .connection(state: .connected),
        .connection(state: .reconnecting(attempt: 3, snapshotAt: at)),
        .connection(state: .offline(reason: "socket closed")),
        .runUpdated(run: run),
        .taskUpdated(task: task),
        .log(entry: LogEntry(seq: 1, at: at, actor: .omni, kind: .note, text: "x")),
        .attention(attention: Attention(id: "A1", taskID: "T2", title: "T2 dừng", detail: "503")),
        .reviewFinished(review: Review(taskID: "T1", verdict: .pass, findings: [], correctionAttempt: 1)),
        .coreRestarted(at: at, interruptedTaskIDs: ["T1"]),
    ]

    @Test(arguments: payloads)
    func everyEventRoundTripsThroughJSON(payload: CoreEvent.Payload) throws {
        let event = CoreEvent(seq: 42, at: Self.at, payload: payload)
        let data = try JSONEncoder().encode(event)
        #expect(try JSONDecoder().decode(CoreEvent.self, from: data) == event)
    }

    @Test func onlyConnectedAcceptsCommands() {
        #expect(ConnectionState.connected.acceptsCommands)
        #expect(ConnectionState.reconnecting(attempt: 1, snapshotAt: Self.at).acceptsCommands == false)
        #expect(ConnectionState.offline(reason: "x").acceptsCommands == false)
    }
}
