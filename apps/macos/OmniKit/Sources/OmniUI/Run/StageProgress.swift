import OmniCore

/// The six Omni SDLC marks and the words beside them.
public struct StageProgress: Equatable, Sendable {
    public enum MarkState: Equatable, Sendable { case done, current, todo }

    public struct Mark: Equatable, Sendable {
        public var stage: OfficeStage
        public var state: MarkState
        public var isHumanStop: Bool { stage.isHumanStop }
    }

    public var current: OfficeStage

    public init(current: OfficeStage) {
        self.current = current
    }

    /// A run's Core stage, folded into its SDLC step.
    public init(run stage: Stage) {
        self.init(current: OfficeStage(stage))
    }

    public var marks: [Mark] {
        OfficeStage.allCases.map { stage in
            let state: MarkState = stage.number < current.number ? .done : stage == current ? .current : .todo
            return Mark(stage: stage, state: state)
        }
    }

    public var summary: String {
        let all = OfficeStage.allCases
        var text = "bước \(current.number) trên \(all.count)"
        if current.number < all.count {
            text += " · tiếp theo \(all[current.number].title)"
        }
        return text
    }

    public var accessibilityLabel: String {
        var text = "Giai đoạn \(current.title), bước \(current.number) trên \(OfficeStage.allCases.count)"
        if current.isHumanStop { text += ", chờ bạn quyết định" }
        return text
    }
}

extension OfficeStage {
    /// Step names stay in English, as in the think–plan–cook skills.
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}
