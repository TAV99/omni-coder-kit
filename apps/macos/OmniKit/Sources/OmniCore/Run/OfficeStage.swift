/// The Omni SDLC steps the app shows: Think → Plan → Cook → Check → Review → Ship.
/// They group Core's durable stages; Core itself keeps its own names.
public enum OfficeStage: String, CaseIterable, Codable, Sendable {
    case think, plan, cook, check, review, ship

    /// Core's run stages: the skill step belongs to Plan, fix to Cook, accept to Review.
    public init(_ stage: Stage) {
        self = switch stage {
        case .think: .think
        case .skill, .plan: .plan
        case .cook, .fix: .cook
        case .check: .check
        case .accept: .review
        case .ship: .ship
        }
    }

    /// A Lead conversation before its run: talking is Think, a design or team is Plan,
    /// and a started run is Cook until the run itself reports more.
    public static func discovery(_ snapshot: CoreIPC.DiscoverySnapshot) -> OfficeStage {
        if snapshot.runId != nil { return .cook }
        if snapshot.design != nil || snapshot.approved || snapshot.assembly != nil { return .plan }
        return .think
    }

    /// Steps that wait for the person: approving the plan, accepting the candidate, shipping it.
    public var isHumanStop: Bool {
        switch self {
        case .plan, .review, .ship: true
        default: false
        }
    }

    /// One-based position, as shown in "bước 3 trên 6".
    public var number: Int { Self.allCases.firstIndex(of: self)! + 1 }
}
