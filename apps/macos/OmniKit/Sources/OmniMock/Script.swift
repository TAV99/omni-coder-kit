import Foundation
import OmniCore

/// The pieces of the Atlas Store story, as scenario steps.
enum Script {
    typealias Step = Scenario.Step

    static func log(_ actor: LogActor, _ kind: LogKind, _ text: String, raw: String? = nil) -> CoreEvent.Payload {
        .log(entry: LogEntry(seq: 0, at: .distantPast, actor: actor, kind: kind, text: text, raw: raw))
    }

    static let auth = LogActor.role(name: "Auth")
    static let ui = LogActor.role(name: "UI")
    static let reviewer = LogActor.role(name: "Reviewer")

    /// The Lead has a plan and the run stops for approval.
    static let plan: [Step] = [
        Step(after: .zero, .connection(state: .connected)),
        Step(after: .zero, .runUpdated(run: AtlasStore.run(stage: .think))),
        Step(after: .seconds(1), log(.omni, .run, "Bắt đầu run thật cho Atlas Store (\(AtlasStore.sampleLabel))")),
        Step(after: .seconds(2), .runUpdated(run: AtlasStore.run(stage: .plan))),
        Step(after: .zero, .taskUpdated(task: AtlasStore.t1(.waiting))),
        Step(after: .zero, .taskUpdated(task: AtlasStore.t2(.waiting))),
        Step(after: .zero, .taskUpdated(task: AtlasStore.review(.waiting))),
        Step(after: .seconds(1), log(.lead, .plan, "Kế hoạch v1: T1 cho Auth, T2 cho UI, review độc lập bắt buộc")),
        Step(after: .zero, .attention(attention: Attention(id: "plan", taskID: nil, title: "Kế hoạch chờ bạn duyệt", detail: "Chưa agent nào bắt đầu."))),
    ]

    /// After approval: both workers start and T2's model stops answering.
    static let approveStart: [Step] = [
        Step(after: .zero, log(.you, .approval, "Duyệt kế hoạch v1")),
        Step(after: .zero, .runUpdated(run: AtlasStore.run(stage: .cook))),
        Step(after: .seconds(1), .taskUpdated(task: AtlasStore.t1(.running(step: "read")))),
        Step(after: .zero, .taskUpdated(task: AtlasStore.t2(.running(step: "read")))),
        Step(after: .zero, log(.omni, .dispatch, "Giao T1 cho Auth, T2 cho UI")),
        Step(after: .seconds(20), log(auth, .fileRead, "Đọc src/auth/session.ts, providers/email.ts và 4 tệp khác")),
        Step(after: .seconds(30), log(auth, .skill, "Chọn skill: oauth-provider, keep-existing-flow")),
        Step(after: .seconds(15), .taskUpdated(task: AtlasStore.t1(.running(step: "draft")))),
        Step(after: .seconds(10), log(ui, .error, "gemini-2.5-pro không phục vụ (503)", raw: "status: 503 Service Unavailable\nmodel: gemini-2.5-pro")),
        Step(after: .zero, .taskUpdated(task: AtlasStore.t2(.interrupted(reason: "model unavailable")))),
        Step(after: .zero, .attention(attention: Attention(id: "t2-503", taskID: "T2", title: "T2 dừng vì model Gemini không khả dụng", detail: "Chọn model tương thích rồi thử lại. Không tệp nào bị thay đổi."))),
        Step(after: .seconds(15), log(auth, .proposal, "Đang soạn đề xuất cho providers/apple.ts (chưa áp dụng)")),
    ]

    /// T1 finishes its draft.
    static let t1Finishes: [Step] = [
        Step(after: .seconds(60), .taskUpdated(task: AtlasStore.t1(.proposed, draft: AtlasStore.t1Proposal))),
        Step(after: .zero, log(auth, .proposal, "T1 đề xuất 4 tệp, +182 −21 (chưa áp dụng)")),
    ]

    static func retry(_ task: SquadTask, model: String, from start: RetryStart) -> [Step] {
        var running = task
        running.attempt += 1
        running.model = model
        running.state = .running(step: start == .draft ? "draft" : "read")
        if start == .scratch {
            running.draft = nil
            running.filesRead = []
        }
        var done = running
        done.state = .proposed
        done.draft = task.id == "T1" ? AtlasStore.t1Proposal : AtlasStore.t2Proposal
        let actor = LogActor.role(name: task.role)
        let from = start == .draft ? "từ bản nháp" : "từ đầu"
        return [
            Step(after: .zero, log(.you, .approval, "Thử lại \(task.id) với \(model), \(from) (lần \(running.attempt))")),
            Step(after: .zero, .taskUpdated(task: running)),
            Step(after: .seconds(40), .taskUpdated(task: done)),
            Step(after: .zero, log(actor, .proposal, "\(task.id) đề xuất \(done.draft?.files.count ?? 0) tệp (chưa áp dụng)")),
        ]
    }

    static func review(passes: Bool, attempt: Int, t2: SquadTask) -> [Step] {
        let result = passes ? AtlasStore.passedReview(attempt: attempt) : AtlasStore.failedReview(attempt: attempt)
        var t2Passed = t2
        t2Passed.state = .reviewPassed
        var steps: [Step] = [
            Step(after: .zero, .runUpdated(run: AtlasStore.run(stage: .check))),
            Step(after: .zero, .taskUpdated(task: AtlasStore.review(.running(step: "review")))),
            Step(after: .zero, log(reviewer, .check, "Đọc đề xuất của T1 và T2")),
            Step(after: .seconds(30), .reviewFinished(review: result)),
            Step(after: .zero, .taskUpdated(task: AtlasStore.t1(passes ? .reviewPassed : .reviewFailed, draft: AtlasStore.t1Proposal))),
            Step(after: .zero, .taskUpdated(task: t2Passed)),
        ]
        if passes {
            steps += [
                Step(after: .zero, .taskUpdated(task: AtlasStore.review(.reviewPassed))),
                Step(after: .zero, .runUpdated(run: AtlasStore.run(stage: .accept))),
                Step(after: .zero, .attention(attention: Attention(id: "accept", taskID: nil, title: "Đề xuất chờ bạn chấp nhận", detail: "Chấp nhận chỉ lưu patch. Repo chưa đổi."))),
            ]
        } else {
            steps += [
                Step(after: .zero, .taskUpdated(task: AtlasStore.review(.waiting))),
                Step(after: .zero, .runUpdated(run: AtlasStore.run(stage: .fix))),
                Step(after: .zero, .attention(attention: Attention(id: "review-t1", taskID: "T1", title: "Review chưa đạt: Đề xuất thay đổi xác thực", detail: "\(result.mustFix.count) lỗi phải sửa."))),
            ]
        }
        return steps
    }

    static func correction(attempt: Int, findingIDs: [String], note: String) -> [Step] {
        [
            Step(after: .zero, log(.you, .approval, "Yêu cầu sửa T1 (\(findingIDs.count) mục, lần \(attempt) trên \(Review.correctionLimit))", raw: note.isEmpty ? nil : note)),
            Step(after: .zero, .taskUpdated(task: AtlasStore.t1(.running(step: "fix"), draft: AtlasStore.t1Proposal))),
            Step(after: .seconds(30), .taskUpdated(task: AtlasStore.t1(.proposed, draft: AtlasStore.t1Proposal))),
            Step(after: .zero, log(auth, .proposal, "Fix \(attempt): sửa theo kết quả review (chưa áp dụng)")),
        ]
    }

    static func coreRestart(snapshotAt: Date) -> [Step] {
        [
            Step(after: .seconds(20), .connection(state: .reconnecting(attempt: 1, snapshotAt: snapshotAt))),
            Step(after: .seconds(5), .coreRestarted(at: .now, interruptedTaskIDs: ["T1"])),
            Step(after: .zero, .connection(state: .connected)),
            Step(after: .zero, log(.omni, .attention, "Core khởi động lại. Lượt của T1 bị cắt; không có gì tự chạy lại.")),
            Step(after: .zero, .attention(attention: Attention(id: "restart", taskID: "T1", title: "T1 bị gián đoạn khi Core khởi động lại", detail: "Chạy lại từ bản nháp hoặc từ đầu."))),
        ]
    }

    static func offline(snapshotAt: Date) -> [Step] {
        [
            Step(after: .seconds(10), .connection(state: .reconnecting(attempt: 1, snapshotAt: snapshotAt))),
            Step(after: .seconds(5), .connection(state: .reconnecting(attempt: 2, snapshotAt: snapshotAt))),
            Step(after: .seconds(10), .connection(state: .reconnecting(attempt: 3, snapshotAt: snapshotAt))),
            Step(after: .seconds(20), .connection(state: .connected)),
            Step(after: .zero, log(.omni, .note, "Đã kết nối lại với Core")),
        ]
    }
}

extension Array where Element == Scenario.Step {
    /// The same steps with no pauses, for replaying the earlier part of the story.
    var immediate: [Scenario.Step] { map { Scenario.Step(after: .zero, $0.payload) } }
}
