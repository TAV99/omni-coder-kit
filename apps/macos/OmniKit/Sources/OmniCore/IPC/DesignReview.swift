import Foundation

// Lead P3: design review, team assembly and atomic run handoff (`v1.design_propose`,
// `v1.design_edit`, `v1.design_decide`, `v1.team_propose`, `v1.design_start_plan`).
// Wire contract: native/LEAD-DISCOVERY.md, native/LEAD-EXECUTION.md.

extension CoreIPC {
    /// Editable local design revision sent on `v1.design_edit`.
    public struct DesignProposal: Codable, Sendable, Equatable {
        public var goal: String
        public var approach: String
        public var acceptance: String

        public init(goal: String = "", approach: String = "", acceptance: String = "") {
            self.goal = goal
            self.approach = approach
            self.acceptance = acceptance
        }

        public init(from design: DiscoveryDesign) {
            self.goal = design.goal
            self.approach = design.approach
            self.acceptance = design.acceptance
        }

        /// Exact shared goal format Core builds and validates against the 8,192-byte UTF-8 bound.
        public var sharedGoal: String {
            "\(goal)\n\nThiết kế\n\(approach)\n\nTiêu chí nghiệm thu\n\(acceptance)"
        }

        public var sharedGoalBytes: Int { sharedGoal.utf8.count }

        public var fitsByteLimit: Bool {
            sharedGoalBytes <= CoreIPC.maxDiscoveryTextBytes
        }

        public var isNonBlank: Bool {
            !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !approach.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !acceptance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !goal.contains("\0") && !approach.contains("\0") && !acceptance.contains("\0")
        }

        public func matches(_ design: DiscoveryDesign?) -> Bool {
            guard let design else { return false }
            return goal == design.goal && approach == design.approach && acceptance == design.acceptance
        }
    }

    /// Explicit human decision bound to an exact design digest on `v1.design_decide`.
    public enum DesignDecision: String, Codable, Sendable, Equatable {
        case approve
        case reject
    }
}

extension CoreIPC.DiscoveryEntry {
    /// Recorded design decision (`approve` or `reject`) for `design_decide` entries.
    public var designDecision: CoreIPC.DesignDecision? {
        input["decision"]?.string.flatMap(CoreIPC.DesignDecision.init(rawValue:))
    }

    /// Design or assembly digest recorded on input or output.
    public var stepDigest: String? {
        input["digest"]?.string ?? output?["digest"]?.string
    }

    /// Design revision produced by `design_propose` or `design_edit`.
    public var designOutput: CoreIPC.DiscoveryDesign? {
        Self.decodeJSON(output)
    }

    /// Resolved team preview produced by `team_propose` or `team_route`.
    public var assemblyOutput: CoreIPC.DiscoveryAssembly? {
        Self.decodeJSON(output)
    }

    /// Preset name submitted on `team_propose` or `team_route`.
    public var presetName: String? { input["preset"]?.string }

    /// Explicit worker names submitted on `team_propose`, if any.
    public var selectedWorkers: [String]? { input["workers"]?.strings }

    private static func decodeJSON<T: Decodable>(_ value: JSONValue?) -> T? {
        guard let value, value != .null,
              let data = try? JSONEncoder().encode(value) else { return nil }
        return try? RPC.decoder().decode(T.self, from: data)
    }
}

extension RustCoreClient {
    struct DesignProposeParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        /// The rest only when Core supports them.
        var text: String? = nil
        var lead: CoreIPC.LeadRequirement? = nil
    }

    struct DesignEditParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let design: CoreIPC.DesignProposal
    }

    struct DesignDecideParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let digest: String
        let decision: CoreIPC.DesignDecision
    }

    struct TeamProposeParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let preset: String
        let test: String
        let workers: [String]?
        let workerQuestions: Bool?
        let executionPolicy: CoreIPC.ExecutionPolicy?
        var lead: CoreIPC.TeamLead? = nil
    }

    struct DesignStartPlanParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let digest: String
    }

    // MARK: P3 Capabilities

    public static func supportsDesignPropose(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.design_propose")
    }

    public static func supportsDesignEdit(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.design_edit")
    }

    public static func supportsDesignDecide(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.design_decide")
    }

    public static func supportsTeamPropose(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.team_propose")
    }

    public static func supportsDesignStartPlan(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.design_start_plan")
    }

    public static func supportsDesignReview(_ health: CoreIPC.Health) -> Bool {
        supportsDesignPropose(health) && supportsDesignEdit(health) && supportsDesignDecide(health)
    }

    public static func supportsTeamAssembly(_ health: CoreIPC.Health) -> Bool {
        supportsDesignReview(health) && supportsTeamPropose(health) && supportsDesignStartPlan(health)
    }

    public var supportsDesignPropose: Bool { Self.supportsDesignPropose(health) }
    public var supportsDesignEdit: Bool { Self.supportsDesignEdit(health) }
    public var supportsDesignDecide: Bool { Self.supportsDesignDecide(health) }
    public var supportsTeamPropose: Bool { Self.supportsTeamPropose(health) }
    public var supportsDesignStartPlan: Bool { Self.supportsDesignStartPlan(health) }
    public var supportsDesignReview: Bool { Self.supportsDesignReview(health) }
    public var supportsTeamAssembly: Bool { Self.supportsTeamAssembly(health) }

    // MARK: Five P3 RPC calls

    /// Asynchronous Lead turn that drafts a shared design from settled discovery chat.
    public func designPropose(thread: Int64, version: Int64, key: String,
                              options: CoreIPC.TurnOptions? = nil) async throws -> CoreIPC.DiscoveryReceipt {
        try check(options)
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key) else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.DiscoveryReceipt = try await call(
            "v1.design_propose",
            DesignProposeParams(thread: thread, version: version, key: key, text: options?.text, lead: options?.lead)
        )
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Synchronous local design revision. Produces a new digest requiring explicit review.
    public func designEdit(thread: Int64, version: Int64, key: String,
                           design: CoreIPC.DesignProposal) async throws -> CoreIPC.DiscoveryReceipt {
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key), design.isNonBlank else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.DiscoveryReceipt = try await call(
            "v1.design_edit",
            DesignEditParams(thread: thread, version: version, key: key, design: design)
        )
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Approves or rejects the exact design digest at `version`. Approving never starts a run.
    public func designDecide(thread: Int64, version: Int64, key: String, digest: String,
                             decision: CoreIPC.DesignDecision) async throws -> CoreIPC.DiscoveryReceipt {
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key), !digest.isEmpty else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.DiscoveryReceipt = try await call(
            "v1.design_decide",
            DesignDecideParams(thread: thread, version: version, key: key, digest: digest, decision: decision)
        )
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Proposes a worker subset from a saved preset. Omitting `workers` runs one Lead turn;
    /// passing a nonempty `workers` list resolves locally. Optional policy and worker questions
    /// are omitted unless explicitly opted in and supported by the connected Core.
    public func teamPropose(thread: Int64, version: Int64, key: String, preset: String, test: String,
                            workers: [String]? = nil, workerQuestions: Bool = false,
                            executionPolicy: CoreIPC.ExecutionPolicy? = nil,
                            lead: CoreIPC.TeamLead? = nil) async throws -> CoreIPC.DiscoveryReceipt {
        try check(.init(teamLead: lead))
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key),
              !preset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !test.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw IPCError.invalidRequest
        }
        if let executionPolicy {
            guard supportsExecutionPolicy else { throw IPCError.unsupported("v1.execution_report") }
            if executionPolicy.usesWorktrees {
                guard supportsTaskWorktrees else { throw IPCError.unsupported("v1.task_workspaces") }
            }
            // Core picks the team here, so pin coverage is checked on the returned assembly.
            let issues = workerSupport.issues(executionPolicy)
            guard issues.isEmpty else { throw IPCError.workerPolicy(issues.joined(separator: " ")) }
            guard executionPolicy.isValid else { throw IPCError.invalidRequest }
        }
        if workerQuestions {
            guard health.supports("v1.worker_dialogue") && health.supports("v1.worker_answer") else {
                throw IPCError.unsupported("v1.worker_dialogue")
            }
        }
        let params = TeamProposeParams(
            thread: thread,
            version: version,
            key: key,
            preset: preset,
            test: test,
            workers: workers,
            workerQuestions: workerQuestions ? true : nil,
            executionPolicy: executionPolicy?.submitted,
            lead: lead
        )
        let receipt: CoreIPC.DiscoveryReceipt = try await call("v1.team_propose", params)
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Atomically creates and links one interactive coordinate run for the reviewed assembly digest.
    /// Workers still wait for separate plan approval on the returned run ID.
    public func designStartPlan(thread: Int64, version: Int64, key: String,
                                digest: String) async throws -> CoreIPC.Started {
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key), !digest.isEmpty else {
            throw IPCError.invalidRequest
        }
        let started: CoreIPC.Started = try await call(
            "v1.design_start_plan",
            DesignStartPlanParams(thread: thread, version: version, key: key, digest: digest)
        )
        guard started.id > 0 else { throw IPCError.invalidResponse }
        return started
    }
}

/// Vietnamese wording for design review, team assembly and fallback coverage changes.
public enum DesignReviewText {
    public static func fallbackSummary(for worker: CoreIPC.Agent, in preset: [CoreIPC.Agent]?) -> (retained: [String], removed: [String]) {
        let retained = worker.fallbackWorkers ?? []
        let original = preset?.first(where: { $0.name == worker.name })?.fallbackWorkers ?? retained
        let removed = original.filter { !retained.contains($0) }
        return (retained, removed)
    }

    public static func grantsSummary(for agent: CoreIPC.Agent) -> String {
        var parts: [String] = []
        if let scope = agent.scope, !scope.isEmpty {
            parts.append("\(agent.permission == .read ? "đọc" : "phạm vi"): \(scope)")
        }
        if let edit = agent.editFiles, !edit.isEmpty {
            parts.append("sửa: \(edit.joined(separator: ", "))")
        }
        if let create = agent.createFiles, !create.isEmpty {
            parts.append("tạo: \(create.joined(separator: ", "))")
        }
        if let shared = agent.sharedFiles, !shared.isEmpty {
            parts.append("dùng chung: \(shared.joined(separator: ", "))")
        }
        return parts.isEmpty ? "không cấp tệp (\(agent.permission.rawValue))" : parts.joined(separator: " · ")
    }
}
