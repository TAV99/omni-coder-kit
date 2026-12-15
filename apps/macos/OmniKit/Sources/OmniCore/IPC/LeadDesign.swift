import Foundation

/// A local proposal for a coordinated run. Only the selected, reviewed text enters the goal.
/// A proposal can name eligible workers but cannot supply grants, models or CLI arguments.
public struct LeadDesign: Sendable, Equatable {
    public var approach: String
    public var acceptance: String
    public var workers: [String]
    public var openQuestions: [String]

    public init(approach: String, acceptance: String, workers: [String], openQuestions: [String] = []) {
        self.approach = approach
        self.acceptance = acceptance
        self.workers = workers
        self.openQuestions = openQuestions
    }

    public enum Issue: Error, Equatable {
        case requiresCoordination
        case openQuestions
        case incomplete
        case invalidWorkers
        case invalidDraft([String])
    }
}

extension RunDraft {
    /// Build a preview from the original draft on every edit. The caller must show the
    /// resulting goal and roster before submitting it. Core still gates plan execution.
    public func planningDraft(for design: LeadDesign) throws(LeadDesign.Issue) -> RunDraft {
        guard mode == .coordinate else { throw .requiresCoordination }
        guard design.openQuestions.isEmpty else { throw .openQuestions }
        let aim = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let approach = design.approach.trimmingCharacters(in: .whitespacesAndNewlines)
        let acceptance = design.acceptance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !aim.isEmpty, !approach.isEmpty, !acceptance.isEmpty else { throw .incomplete }

        let selected = Set(design.workers)
        let workers = team.filter { $0.role == .worker && selected.contains($0.name) }
        guard !selected.isEmpty, selected.count == design.workers.count,
              Set(workers.map(\.name)) == selected else { throw .invalidWorkers }

        var preview = self
        preview.goal = "\(aim)\n\nThiết kế\n\(approach)\n\nTiêu chí nghiệm thu\n\(acceptance)"
        // Keep preset order and remove routes to workers outside the approved subset.
        preview.team = team.compactMap { member in
            guard member.role == .worker else { return member }
            guard selected.contains(member.name) else { return nil }
            var worker = member
            worker.fallbackWorkers = member.fallbackWorkers?.filter { selected.contains($0) }
            return worker
        }
        let errors = preview.problems
        guard errors.isEmpty else { throw .invalidDraft(errors) }
        return preview
    }
}
