import Foundation

/// The four explicit run modes Core accepts. Kept separate from the preview's rehearsal/real switch.
public enum DesktopMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case rehearse, live, develop, coordinate
    public var id: String { rawValue }

    /// Develop and coordinate run the immutable test suite and accept edit grants.
    public var needsTest: Bool { self == .develop || self == .coordinate }
    public var allowsEdits: Bool { needsTest }
    public var allowsSharedFiles: Bool { self == .coordinate }
}

extension CoreIPC.Mode {
    public var desktop: DesktopMode {
        switch self {
        case .rehearse: .rehearse
        case .live: .live
        case .develop: .develop
        case .coordinate: .coordinate
        }
    }
}

/// The plan on the current gate, compared with the version before it.
public struct PlanProposal: Codable, Equatable, Sendable {
    public let version: Int
    public let reviewer: String?
    public let tasks: [CoreIPC.Assignment]
    /// Task IDs relative to the previous version. Empty when there is no previous version.
    public let added, removed, changed: [String]
    public let previousVersion: Int?
    /// P12: lookups this plan relied on, bound by request and result digests.
    public var toolResults: [CoreIPC.ToolResultRef] = []
    /// D: the normalized policy on the gate, and Core's planned waves under it.
    public var executionPolicy: CoreIPC.ExecutionPolicy? = nil
    public var plannedWaves: [[String]]? = nil

    /// Core's planned waves when the gate carries them; otherwise dependency levels,
    /// where wave 1 has no prerequisites inside the plan.
    public var waves: [[CoreIPC.Assignment]] {
        if let plannedWaves {
            let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return plannedWaves.map { $0.compactMap { byID[$0] } }.filter { !$0.isEmpty }
        }
        let levels = PlanWaves.levels(tasks.map { ($0.id, $0.dependsOn) })
        let count = levels.values.max() ?? 0
        return count == 0 ? [] : (1...count).map { wave in tasks.filter { levels[$0.id] == wave } }
    }
}

public enum PlanWaves {
    /// Longest-path level for each task. A cycle or unknown dependency never loops forever.
    public static func levels(_ items: [(id: String, dependsOn: [String])]) -> [String: Int] {
        let deps = Dictionary(items.map { ($0.id, $0.dependsOn) }, uniquingKeysWith: { first, _ in first })
        var levels: [String: Int] = [:]
        func level(_ id: String, _ seen: Set<String>) -> Int {
            if let known = levels[id] { return known }
            guard !seen.contains(id) else { return 1 }
            let parents = (deps[id] ?? []).filter { deps[$0] != nil }
            let value = 1 + (parents.map { level($0, seen.union([id])) }.max() ?? 0)
            levels[id] = value
            return value
        }
        for item in items { _ = level(item.id, []) }
        return levels
    }
}

public struct GraphNodeView: Codable, Equatable, Sendable, Identifiable {
    public let id, task, owner, executor, status: String
    public let wave: Int
    /// Task starts in this run, including checkpoint settlements. Nil for legacy records.
    public let attempt: Int?
    public let reused: Bool
    public let dependsOn, writes: [String]
    public let reason: String?
    /// Prerequisites that have not completed.
    public let blockedBy: [String]
    /// D: tasks on the longest downstream chain, this one included. Nil without a policy.
    public var criticalDepth: Int? = nil
}

public struct SharedPath: Codable, Equatable, Sendable, Identifiable {
    public let path, first, second, status: String
    public let method: String?
    public var id: String { path }
}

/// Coordinated graph state. Workspace attempt and recovery revision are different counters.
public struct GraphSummary: Codable, Equatable, Sendable {
    public let attempt: Int
    public let revision, retriesRemaining: Int?
    public let exhausted: [Runtime]
    public let nodes: [GraphNodeView]
    public let shared: [SharedPath]
    public let workspaceDigest: String?
    /// Core's waves (P1), which also account for executor serialization.
    public var order: [[String]]? = nil
    /// P13 graph version. Nil unless the run opted in to structural replanning.
    public var graphVersion: Int? = nil
    /// D/E/F: the policy this graph runs under.
    public var executionPolicy: CoreIPC.ExecutionPolicy? = nil

    public var waves: [[GraphNodeView]] {
        if let order {
            let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return order.map { $0.compactMap { byID[$0] } }.filter { !$0.isEmpty }
        }
        let count = nodes.map(\.wave).max() ?? 0
        return count < 1 ? [] : (1...count).map { wave in nodes.filter { $0.wave == wave } }.filter { !$0.isEmpty }
    }
}

/// One entry of the recovery timeline, from Core events only.
public struct RecoveryStep: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case failed, replan, revised, selected, restored, reused, workspace, correction, stopped, cancelled, held, released
    }
    public let id: Int64
    public let at: Date
    public let kind: Kind
    public let taskIDs: [String]
    public let worker, reason: String?
    public let revision, retriesRemaining, attempt: Int?
}

/// A question to the Lead. Delivery and answer are advisory and never change the plan.
public struct LeadExchange: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable { case queued, delivered, answered, failed, undelivered }
    public let id: Int
    public let question: String
    public var state: State
    public var answer: String?
}

public struct ReviewFinding: Codable, Equatable, Sendable, Identifiable {
    public let id, taskID, title, suggestion: String
    public let severity: Severity
    public let path: String?
    public let line: Int?
}

public struct ReviewNotes: Codable, Equatable, Sendable {
    /// APPROVE, NEEDS_FIX or REJECT, as the reviewer sent it.
    public let verdict: String
    public let notes: String
    public let findings: [ReviewFinding]
    /// The workspace attempt the review judged.
    public let attempt: Int
}

/// Build and test evidence for the current workspace attempt.
public struct Validation: Codable, Equatable, Sendable {
    public enum Step: String, Codable, Sendable { case pending, running, passed, failed, skipped }
    public var test: String?
    public var build: Step = .pending
    public var buildDigest: String?
    public var tests: Step = .pending
    public var testedDigest: String?
    public var report: String?
    /// Untrusted compiler or test output. Never copied into the activity log.
    public var diagnostic: String?
    public var correctionsUsed = 0
    public var correctionLimit = 2
    /// A correction was sent and its build, test and review have not all returned.
    public var revalidating = false

    public init(test: String? = nil) { self.test = test }
}

/// What one finished worker turn was given. Not evidence of reads or remaining quota.
public struct TurnRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: Int64
    public let taskID, executor: String
    public let provider: Runtime?
    public let model: String?
    public let inputFiles, skills: [String]
    public let elapsedMs: Int
}

public struct CandidateFile: Codable, Equatable, Sendable, Identifiable {
    public let path: String
    public let created: Bool
    public let added, removed: Int
    public let diff: String
    public let owners: [String]
    /// three_way or editor when Core merged a shared path.
    public let method: String?
    public var id: String { path }
}

/// The single reviewed candidate. Accept and reject apply to all of it.
public struct CandidateView: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, Sendable { case pending, accepted, rejected }
    /// The manifest digest binds the run, job, evidence and reviewed output.
    public let reviewedDigest: String
    /// The digest the test suite ran against.
    public let testedDigest: String?
    public let test: String?
    public let files: [CandidateFile]
    public let decision: Decision
}

/// Facts about the job that the eight-stage line groups away.
public struct RunFacts: Codable, Equatable, Sendable {
    public let key, project, status, phase: String
    public let mode: DesktopMode
    public let test: String?
    public let parent: Int64?
    public let finished: Date?
    public let manualRecovery: Bool
    public let team: [CoreIPC.Agent]

    public var isActive: Bool { ["running", "paused", "cancelling"].contains(status) }
    /// Only these parents qualify for an explicit retry.
    public var canRetry: Bool { ["failed", "interrupted", "cancelled"].contains(status) }
}
