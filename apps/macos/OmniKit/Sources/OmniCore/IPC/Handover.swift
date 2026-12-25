import Foundation

extension CoreIPC {
    /// Everything the hand-over card shows when "Giao cho đội" is pressed. One press sends exactly this.
    public struct HandoverOrder: Sendable, Equatable {
        public let design: DesignProposal
        public let preset: String
        /// The Lead, the reviewer and the chosen workers, as Core will run them.
        public let team: [Agent]
        public let test: String
        public let workerQuestions: Bool
        public let executionPolicy: ExecutionPolicy?
        /// Nil when Core still needs the team's own Lead to match the conversation.
        public let teamLead: TeamLead?

        public var workers: [String] { team.filter { $0.role == .worker }.map(\.name) }

        /// `team` is the whole saved preset. Core drops the other workers, also as backups, so the card does too.
        public init(design: DesignProposal, preset: String, team: [Agent], workers: Set<String>, test: String,
                    workerQuestions: Bool = false, executionPolicy: ExecutionPolicy? = nil, teamLead: TeamLead? = nil) {
            self.teamLead = teamLead
            self.design = design
            self.preset = preset
            self.team = team.filter { $0.role != .worker || workers.contains($0.name) }.map { member in
                var member = member
                member.fallbackWorkers = member.fallbackWorkers?.filter(workers.contains)
                return member
            }
            self.test = test.trimmingCharacters(in: .whitespacesAndNewlines)
            self.workerQuestions = workerQuestions
            self.executionPolicy = executionPolicy
        }

        /// What Core reviewed differently from the card, in words, or nil when it is the same work.
        public func difference(from assembly: DiscoveryAssembly) -> String? {
            if assembly.goal != design.sharedGoal { return "mục tiêu" }
            if assembly.preset != preset || assembly.team.map(\.comparable) != team.map(\.comparable) { return "đội" }
            if assembly.test != test { return "tệp test" }
            if (assembly.workerQuestions ?? false) != workerQuestions
                || (assembly.executionPolicy ?? .init()).choices != (executionPolicy ?? .init()).choices {
                return "tùy chọn chạy"
            }
            return nil
        }
    }
}

extension CoreIPC.Agent {
    /// An empty list or text means the same as a missing one.
    fileprivate var comparable: Self {
        func list(_ value: [String]?) -> [String]? { value?.isEmpty == true ? nil : value }
        func text(_ value: String?) -> String? { value?.isEmpty == true ? nil : value }
        var agent = self
        agent.model = text(model)
        agent.scope = text(scope)
        agent.instructions = text(instructions)
        agent.effort = text(effort)
        agent.editFiles = list(editFiles)
        agent.createFiles = list(createFiles)
        agent.sharedFiles = list(sharedFiles)
        agent.fallbackWorkers = list(fallbackWorkers)
        agent.skills = list(skills)
        if fallbackClis?.isEmpty == true { agent.fallbackClis = nil }
        if skillPins?.isEmpty == true { agent.skillPins = nil }
        return agent
    }
}

extension CoreIPC.ExecutionPolicy {
    /// What the person can choose. Core sets the isolated workspace, its context, artifacts and the CLI
    /// versions itself on every new run, so those never count, and old versions are never sent again.
    public var choices: Self {
        var policy = normalized
        policy.workerContext = nil
        policy.workspace = nil
        policy.workerArtifacts = nil
        if let tools = policy.workerTools, tools == .init(versions: tools.versions) { policy.workerTools = nil }
        return policy
    }
}
