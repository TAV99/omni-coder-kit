import OmniCore

/// The steps of one agent turn, derived from the task's state.
public struct TurnSteps: Equatable, Sendable {
    public enum StepState: Equatable, Sendable { case done, running, todo }

    public struct Step: Equatable, Sendable {
        public var title: String
        public var detail: String
        public var state: StepState
    }

    public var steps: [Step]

    public init(_ task: SquadTask) {
        let reached: Int // index of the running step; 4 means every step is done
        switch task.state {
        case .running(let step): reached = step == "read" ? 0 : 2
        case .waiting: reached = -1
        case .interrupted, .needsYou, .cancelled: reached = task.draft == nil ? 0 : 2
        default: reached = 4
        }
        let isRunning = task.state.isRunning
        func state(_ index: Int) -> StepState {
            if index < reached { return .done }
            if index == reached { return isRunning ? .running : .todo }
            return .todo
        }
        steps = [
            Step(title: "Đọc ngữ cảnh", detail: "\(task.filesRead.count) tệp", state: state(0)),
            Step(title: "Chọn skill", detail: "", state: state(1)),
            Step(title: "Soạn đề xuất", detail: task.draft.map { "\($0.files.count) tệp, chưa áp dụng" } ?? "", state: state(2)),
            Step(title: "Tự kiểm tra (om-check)", detail: "", state: state(3)),
        ]
    }
}

/// What a correction request will send: the findings picked and the attempt it will use.
public struct CorrectionDraft: Equatable, Sendable {
    public var review: Review
    public var selected: Set<String>
    public var note = ""

    public init(review: Review) {
        self.review = review
        selected = Set(review.mustFix.map(\.id))
    }

    public var attemptNumber: Int { review.correctionAttempt + 1 }

    public var canSend: Bool { review.correctionsExhausted == false && selected.isEmpty == false }
}
