/// The eight pipeline stages of a run, in order.
public enum Stage: String, CaseIterable, Codable, Sendable {
    case think, skill, plan, cook, check, fix, accept, ship

    /// Stages where the run waits for the person: after the plan, at Accept and at Ship.
    public var isHumanStop: Bool {
        switch self {
        case .plan, .accept, .ship: true
        default: false
        }
    }

    /// One-based position, as shown in "bước 4 trên 8".
    public var number: Int {
        Self.allCases.firstIndex(of: self)! + 1
    }
}
