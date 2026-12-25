import Darwin
import Foundation

/// Wire types for native/IPC.md. Mock-only presentation types never cross the socket.
public enum CoreIPC {
    public struct Health: Decodable, Sendable {
        public let `protocol`: Int
        public let pid, running: Int
        public let version: String
        public let methods: [String]?
        /// I2: static worker field support. Nil when omitted or unreadable; a bad object never fails health.
        public let workerCapabilities: WorkerCapabilities?
        /// Health carried a capability object that did not decode.
        public let workerCapabilitiesMalformed: Bool
        /// Run budget support. Nil when omitted or unreadable; a bad object never fails health.
        public let runBudgetCapabilities: RunBudgetCapabilities?
        public let runBudgetCapabilitiesMalformed: Bool
        /// B1a and K1. Nil when omitted or unreadable; a bad object never fails health.
        public let autonomyCapabilities: AutonomyCapabilities?
        public let projectReadCapabilities: ProjectReadCapabilities?
        /// K3a. Nil when omitted or unreadable; a bad object never fails health.
        public let discoveryPreviewCapabilities: DiscoveryPreviewCapabilities?
        /// K3b. Nil when omitted or unreadable; a bad object never fails health.
        public let conversationCapabilities: ConversationCapabilities?

        enum CodingKeys: String, CodingKey { case `protocol`, pid, running, version, methods, workerCapabilities, runBudgetCapabilities, autonomyCapabilities, projectReadCapabilities, discoveryPreviewCapabilities, conversationCapabilities }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.protocol = try container.decode(Int.self, forKey: .protocol)
            pid = try container.decode(Int.self, forKey: .pid)
            running = try container.decode(Int.self, forKey: .running)
            version = try container.decode(String.self, forKey: .version)
            methods = try container.decodeIfPresent([String].self, forKey: .methods)
            autonomyCapabilities = try? container.decodeIfPresent(AutonomyCapabilities.self, forKey: .autonomyCapabilities)
            projectReadCapabilities = try? container.decodeIfPresent(ProjectReadCapabilities.self, forKey: .projectReadCapabilities)
            discoveryPreviewCapabilities = try? container.decodeIfPresent(DiscoveryPreviewCapabilities.self, forKey: .discoveryPreviewCapabilities)
            conversationCapabilities = try? container.decodeIfPresent(ConversationCapabilities.self, forKey: .conversationCapabilities)
            if container.contains(.workerCapabilities), (try? container.decodeNil(forKey: .workerCapabilities)) == false {
                let capabilities = try? container.decode(WorkerCapabilities.self, forKey: .workerCapabilities)
                workerCapabilities = capabilities
                workerCapabilitiesMalformed = capabilities == nil
            } else {
                workerCapabilities = nil
                workerCapabilitiesMalformed = false
            }
            if container.contains(.runBudgetCapabilities), (try? container.decodeNil(forKey: .runBudgetCapabilities)) == false {
                let capabilities = try? container.decode(RunBudgetCapabilities.self, forKey: .runBudgetCapabilities)
                runBudgetCapabilities = capabilities
                runBudgetCapabilitiesMalformed = capabilities == nil
            } else {
                runBudgetCapabilities = nil
                runBudgetCapabilitiesMalformed = container.contains(.runBudgetCapabilities)
            }
        }

        public func supports(_ method: String) -> Bool {
            self.protocol == 1 && methods?.contains(method) == true
        }
    }

    public struct Provider: Decodable, Sendable {
        public let provider: Runtime
        public let version, detail: String
        /// The binary printed a version. Login, models and quota remain unknown.
        public let available: Bool
        /// I2: `version` is the complete trimmed output and may be pinned. Missing means false.
        public let workerPinEligible: Bool?
    }

    public enum Role: String, Codable, Sendable { case lead, worker, reviewer }
    public enum Permission: String, Codable, Sendable { case prompt, read, propose, edit }

    /// The Lead CLI, model and effort a discovery thread was opened with.
    public struct LeadRequirement: Codable, Sendable, Equatable {
        public let provider: Runtime
        public let model: String
        public let effort: String
        public init(provider: Runtime, model: String, effort: String = "") {
            self.provider = provider
            self.model = model
            self.effort = effort
        }
    }

    public struct Agent: Codable, Sendable, Equatable {
        public var name: String
        public var role: Role
        public var provider: Runtime
        public var permission: Permission
        public let connection: String
        public var model, scope, instructions: String?
        /// Reasoning effort from the model's catalog levels; nil is the CLI default.
        public var effort: String?
        public var editFiles, createFiles, sharedFiles, fallbackWorkers, skills: [String]?
        /// Ordered CLI routes for a Lead or reviewer (IPC P1). Carried through untouched.
        public var fallbackClis: [FallbackCLI]?
        /// Skill name to SHA-256 of its exact bytes (IPC P2). Carried through untouched;
        /// the app never computes or replaces a pin.
        public var skillPins: [String: String]?

        /// True if this agent is a Lead that keeps `lead`'s CLI, model and effort. Core stores a missing value as "".
        public func keeps(_ lead: LeadRequirement) -> Bool {
            role == .lead && provider == lead.provider && (model ?? "") == lead.model && (effort ?? "") == lead.effort
        }

        /// Files an editor may change or create: its main file, then its edit and create grants (Core's `targets`).
        public var editTargets: [String] {
            [scope ?? ""].filter { !$0.isEmpty } + (editFiles ?? []) + (createFiles ?? [])
        }

        /// Core rejects a partial pin map, so an edited skill list must be pinned again
        /// in the terminal before it can be saved or submitted.
        public var pinsMatchSkills: Bool {
            guard let pins = skillPins, !pins.isEmpty else { return true }
            return Set(pins.keys.map { $0.lowercased() }) == Set((skills ?? []).map { $0.lowercased() })
        }

        /// The one project file or folder a Lead or reviewer reads as it was when the run started.
        /// Setting one grants read. Clearing it returns to prompt-only, which reads the same nothing.
        public var readScope: String {
            get { permission == .read ? scope ?? "" : "" }
            set {
                scope = newValue.isEmpty ? nil : newValue
                permission = newValue.isEmpty ? .prompt : .read
            }
        }

        /// Core's rule for a read scope: relative, no dot segment, no backslash, colon or control character.
        public static func isReadScope(_ path: String) -> Bool {
            var trimmed = Substring(path)
            while trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
            return path.utf8.count <= 512
                && !path.contains("\\") && !path.contains(":")
                && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
                && trimmed.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
        }

        public init(name: String, role: Role, provider: Runtime, permission: Permission = .prompt) {
            self.name = name
            self.role = role
            self.provider = provider
            self.permission = permission
            connection = "cli"
        }
    }

    public struct FallbackCLI: Codable, Sendable, Equatable {
        public var provider: Runtime
        public var model: String?
        public var effort: String?

        public init(provider: Runtime, model: String? = nil, effort: String? = nil) {
            self.provider = provider
            self.model = model
            self.effort = effort
        }
    }

    static func requireCLI(_ team: [Agent]) throws {
        guard team.allSatisfy({ $0.connection == "cli" }) else { throw IPCError.cliOnly }
    }

    public enum Mode: Equatable, Sendable {
        case rehearse, live, develop(test: String), coordinate(test: String)
    }

    /// Keep this value and its key intact if the submission response is lost.
    public struct Job: Encodable, Sendable {
        public let key, project, goal: String
        public let team: [Agent]
        public let rehearsal, coordinated: Bool
        public let test: String?
        public let allowPaid = false
        public let interactive, manualRecovery: Bool?
        /// P8: lets the Lead ask typed questions before planning. Omitted when false.
        public let interactiveQuestions: Bool?
        /// P12: the Lead may ask for read-only local lookups while planning. Omitted when false.
        public let localTools: Bool?
        /// P13: the Lead may restructure unfinished tasks between waves after review. Omitted when false.
        public let structuralReplans: Bool?
        /// P14: exact reviewed note versions for the Lead, in priority order. Omitted when empty.
        public let leadNotes: [NoteRef]?
        /// D/E/F: the reviewed scheduling, context and workspace policy. Omitted unless the person opted in.
        public let executionPolicy: ExecutionPolicy?
        /// Lead P4: lets workers ask one required clarification question during execution. Omitted when false.
        public let workerQuestions: Bool?
        public let parent: Int64?
        public let shareHandoff: Bool

        public init(key: String, project: URL, goal: String, team: [Agent], mode: Mode,
                    parent: Int64? = nil, shareHandoff: Bool = false,
                    interactive: Bool = false, manualRecovery: Bool = false,
                    interactiveQuestions: Bool = false, localTools: Bool = false,
                    structuralReplans: Bool = false, leadNotes: [NoteRef] = [],
                    executionPolicy: ExecutionPolicy? = nil,
                    workerQuestions: Bool = false) throws {
            try CoreIPC.requireCLI(team)
            guard project.isFileURL, !shareHandoff || parent != nil, !interactiveQuestions || interactive,
                  !localTools || (interactive && mode != .rehearse) else {
                throw IPCError.invalidRequest
            }
            if structuralReplans {
                guard interactive, case .coordinate = mode else { throw IPCError.invalidRequest }
            }
            self.structuralReplans = structuralReplans ? true : nil
            if workerQuestions {
                guard interactive, case .coordinate = mode else { throw IPCError.invalidRequest }
            }
            self.workerQuestions = workerQuestions ? true : nil
            // Core binds a policy only to an interactive coordinated run with a test.
            if let executionPolicy {
                guard interactive, case .coordinate = mode, executionPolicy.isValid else { throw IPCError.invalidRequest }
            }
            self.executionPolicy = executionPolicy?.submitted
            guard leadNotes.isEmpty || (mode != .rehearse && leadNotes.count <= CoreIPC.maxLeadNotes
                                        && Set(leadNotes.map(\.id)).count == leadNotes.count) else {
                throw IPCError.invalidRequest
            }
            self.leadNotes = leadNotes.isEmpty ? nil : leadNotes
            self.localTools = localTools ? true : nil
            self.interactive = interactive ? true : nil
            self.interactiveQuestions = interactiveQuestions ? true : nil
            self.manualRecovery = manualRecovery ? true : nil
            self.key = key
            // Foundation normalizes /private/tmp to /tmp. Rust compares the
            // submitted directory against the canonical POSIX path byte for byte.
            guard let resolved = realpath(project.path, nil) else { throw IPCError.invalidRequest }
            defer { free(resolved) }
            self.project = String(cString: resolved)
            self.goal = goal
            self.team = team
            self.parent = parent
            self.shareHandoff = shareHandoff
            rehearsal = mode == .rehearse
            switch mode {
            case .rehearse, .live: coordinated = false; test = nil
            case .develop(let path): coordinated = false; test = path
            case .coordinate(let path): coordinated = true; test = path
            }
        }
    }

    public struct Started: Decodable, Sendable {
        public let id: Int64
        public let replayed: Bool
    }

    public struct ControlResult: Decodable, Sendable {
        public let id: Int64
        public let status: String
    }

    public struct Summary: Decodable, Sendable, Identifiable, Equatable {
        public let id: Int64
        public let project, status, phase, goal: String
        public let started: Date
        public let rehearsal: Bool
        /// P1 fields; nil from an older Core.
        public let mode: String?
        public let parent: Int64?
        public let finished: Date?
        public let throughSeq: Int64?
    }

    public struct Run: Decodable, Sendable, Identifiable {
        public let id: Int64
        public let key, project, goal, status, phase: String
        public let started: Date
        public let finished: Date?
        public let output, error, test: String?
        public let parent: Int64?
        public let team: [Agent]
        public let rehearsal: Bool
        public let coordinated, shareHandoff, allowPaid, interactive, manualRecovery, interactiveQuestions: Bool?
        /// P12: the submitted local tools flag. Nil from an older Core.
        public let localTools: Bool?
        /// P13: the submitted structural replanning flag.
        public let structuralReplans: Bool?
        /// P14: the frozen note references, in priority order.
        public let leadNotes: [NoteRef]?
        /// D/E/F: the normalized policy Core bound to the job. Nil when the run has none.
        public let executionPolicy: ExecutionPolicy?
        /// Lead P4: whether worker clarification questions were opted in on this run.
        public let workerQuestions: Bool?
        /// A localizable terminal cause (IPC "Terminal error codes"). Nil when absent or unknown.
        public let errorCode: String?

        public var mode: Mode {
            if rehearsal { return .rehearse }
            guard let test else { return .live }
            return coordinated == true ? .coordinate(test: test) : .develop(test: test)
        }

        public var reviewer: Agent? { team.first { $0.role == .reviewer } }
    }

    public struct Snapshot: Decodable, Sendable {
        public let run: Run
        public let graph: Graph?
        public let throughSeq: Int64
        public let gate: Gate?
        public let turns: [Turn]?
        public let chatOpen: Bool?
        /// The CLI currently serving the Lead and reviewer (P1).
        public let roles: Roles?
        /// Agent name to skill name to SHA-256, as resolved before any model call (P2).
        public let skillManifest: [String: [String: String]]?
        /// P10: unstarted task IDs that may be steered now, and whether a request is pending. Advisory.
        public let steeringTasks: [String]?
        public let steeringBusy: Bool?
        /// P13: a structural request may be submitted now. Absent unless the run opted in.
        public let canProposeReplan: Bool?
        /// Lead P4: live pending worker questions on unpaused active turns. Absent = empty.
        public let workerQuestions: [WorkerQuestionGroup]?
    }

    public struct Graph: Decodable, Sendable {
        public let id: Int64
        public let status: String
        public let attempt: Int
        public let revision, retriesRemaining: Int?
        public let exhaustedProviders: [Runtime]?
        public let tasks: [Node]
        public let sharedFiles: [String: Overlap]
        public let workspaceDigest: String?
        /// Core's own topology (P1). Prefer these over values derived from depends_on.
        public let edges: [Edge]?
        public let waves: [Wave]?
        /// P13: 1 for the first graph, plus one per accepted structural change.
        public let graphVersion: Int?
        /// D/E/F: the policy this graph runs under. Nil for a run without one.
        public let executionPolicy: ExecutionPolicy?
    }

    public struct Overlap: Decodable, Sendable {
        public let path, first, second, status: String
        public let digest, method: String?
    }

    public struct Node: Decodable, Sendable, Identifiable {
        public let id, worker, task, status: String
        public let dependsOn, writes: [String]
        public let wave: Int
        public let taskAttempt: Int?
        public let summary, reason: String?
        /// Unfinished prerequisites, as Core computed them (P1).
        public let blockedBy: [String]?
        /// D: tasks on the longest downstream chain, this one included. Only under a policy.
        public let criticalDepth: Int?
        private let assigned: String?
        private let restored: Bool?
        public var executor: String { assigned ?? worker }
        public var reused: Bool { restored ?? false }

        enum CodingKeys: String, CodingKey {
            case id, worker, task, status, dependsOn, writes, wave, taskAttempt, summary, reason, blockedBy, criticalDepth
            case assigned = "executor", restored = "reused"
        }
    }

    public struct Event: Decodable, Sendable {
        public let seq: Int64
        public let at: Date
        public let phase, agent, kind: String
        /// Untrusted, possibly private source. Never forward verbatim to the visible log.
        public let message: String
    }

    /// The persistent cursor is local to a run. Gaps in global SQLite seq are normal.
    public struct Cursor: Sendable {
        public let runID: Int64
        public private(set) var after: Int64

        public init(runID: Int64, after: Int64 = 0) {
            self.runID = runID
            self.after = after
        }

        public mutating func consume(_ page: [Event], runID: Int64, through: Int64) throws -> [Event] {
            guard self.runID == runID, after >= 0, through >= after, page.count <= 8,
                  zip(page, page.dropFirst()).allSatisfy({ $0.seq < $1.seq }),
                  page.allSatisfy({ $0.seq > 0 && $0.seq <= through })
            else { throw IPCError.invalidCursor }
            let fresh = page.filter { $0.seq > after }
            if let last = fresh.last { after = last.seq }
            return fresh
        }
    }
}
