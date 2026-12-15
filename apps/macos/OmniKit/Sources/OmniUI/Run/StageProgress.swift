import OmniCore

/// The eight pipeline marks and the words beside them.
public struct StageProgress: Equatable, Sendable {
    public enum MarkState: Equatable, Sendable { case done, current, todo }

    public struct Mark: Equatable, Sendable {
        public var stage: Stage
        public var state: MarkState
        public var isHumanStop: Bool { stage.isHumanStop }
    }

    public var current: Stage

    public init(current: Stage) {
        self.current = current
    }

    public var marks: [Mark] {
        Stage.allCases.map { stage in
            let state: MarkState = stage.number < current.number ? .done : stage == current ? .current : .todo
            return Mark(stage: stage, state: state)
        }
    }

    public var summary: String {
        var text = "bước \(current.number) trên \(Stage.allCases.count)"
        if current.number < Stage.allCases.count {
            text += " · tiếp theo \(Stage.allCases[current.number].title)"
        }
        return text
    }

    public var accessibilityLabel: String {
        var text = "Giai đoạn \(current.title), bước \(current.number) trên \(Stage.allCases.count)"
        if current.isHumanStop { text += ", chờ bạn quyết định" }
        return text
    }
}

extension Stage {
    /// Pipeline names stay in English, as on the canvas.
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}
