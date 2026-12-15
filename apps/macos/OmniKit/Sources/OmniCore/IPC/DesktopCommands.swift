import Foundation

extension CoreIPC {
    public struct Gate: Codable, Sendable, Equatable {
        public let kind: String
        public let version: Int
        public let tasks: [Assignment]?
        public let taskId, executor, reason, reviewer: String?
        public let options: [String]?
        public let findings: [Issue]?
        /// P8 clarification: the group ID and its questions. Version is the question version.
        public let questionId: String?
        public let questions: [Question]?
        /// P10 steering proposal: before and after instructions bound to the request and digests.
        public let requestId, before, after, baseDigest, proposalDigest: String?
        public let baseRevision: Int?
        /// P12 tool gate: the adapter and operation the Lead asks for. Arguments stay in the private preview.
        public let adapter, operation, transport: String?
        /// P12: lookups a plan relied on, in order, bound by digests.
        public let toolResults: [ToolResultRef]?
        /// D: the normalized policy and Core's planned waves on a plan gate.
        public var executionPolicy: ExecutionPolicy? = nil
        public var waves: [Wave]? = nil
    }

    public struct Turn: Codable, Sendable, Equatable {
        public let taskId: String
        public let turnId: Int64
        public let paused, stopping: Bool
    }

    public struct Assignment: Codable, Sendable, Equatable {
        public let id, task, worker: String
        public let dependsOn, writes: [String]
    }

    public struct Issue: Codable, Sendable, Equatable {
        public let id, taskId, severity, title, suggestion: String
        public let path: String?
        public let line: Int?
    }

    public struct Assessment: Codable, Sendable, Equatable {
        public let verdict, notes: String
        public let findings: [Issue]
    }

    public struct Manifest: Decodable, Sendable {
        public let id: Int64
        public let digest: String
        public let files: [File]
        public struct File: Decodable, Sendable {
            public let path: String
            public let created: Bool
        }
    }

    public struct Integration: Decodable, Sendable {
        public let id: Int64
        public let status: String
        public let canPreview, requiresTerminal: Bool
    }
}

extension RustCoreClient {
    private struct Command: Encodable {
        let id: Int64
        var version: Int?
        var note, text, taskId, worker: String?
        var findingIds: [String]?
        var turnId: Int64?
        var digest, path: String?
        var accept: Bool?
    }

    private struct Ack: Decodable { let id: Int64; let accepted: Bool }
    private struct Candidate: Decodable {
        let id: Int64
        let digest: String
        let path, diff, patch: String?
        let evidence: CoreIPC.TestEvidence?
    }

    private func submit(_ method: String, _ command: Command) async throws {
        let ack: Ack = try await call("v1." + method, command)
        guard ack.id == command.id, ack.accepted else { throw IPCError.invalidResponse }
    }

    public func approvePlan(_ id: Int64, version: Int) async throws {
        try await submit("approve_plan", Command(id: id, version: version))
    }

    public func requestPlanChange(_ id: Int64, version: Int, note: String) async throws {
        try await submit("request_plan_change", Command(id: id, version: version, note: note))
    }

    public func sendLeadMessage(_ id: Int64, text: String) async throws {
        try await submit("send_lead_message", Command(id: id, text: text))
    }

    public enum TurnAction: String, Sendable {
        case pause = "pause_task", resume = "resume_task", stop = "stop_turn", cancel = "cancel_task"
    }

    public func control(_ id: Int64, turn: CoreIPC.Turn, action: TurnAction) async throws {
        try await submit(action.rawValue, Command(id: id, taskId: turn.taskId, turnId: turn.turnId))
    }

    public func recoveryOptions(_ id: Int64, taskID: String) async throws -> CoreIPC.Gate {
        try await call("v1.recovery_options", Command(id: id, taskId: taskID))
    }

    public func recover(_ id: Int64, gate: CoreIPC.Gate, worker: String) async throws {
        guard gate.kind == "recovery", gate.options?.contains(worker) == true else { throw IPCError.invalidRequest }
        try await submit(worker == gate.executor ? "retry_task" : "reassign_task",
                         Command(id: id, version: gate.version, taskId: gate.taskId, worker: worker))
    }

    public func correct(_ id: Int64, version: Int, taskID: String, findingIDs: [String], note: String) async throws {
        try await submit("send_correction", Command(id: id, version: version, note: note, taskId: taskID, findingIds: findingIDs))
    }

    public func changes(_ id: Int64) async throws -> CoreIPC.Manifest {
        let manifest: CoreIPC.Manifest = try await call("v1.changes", Command(id: id))
        guard manifest.id == id, Set(manifest.files.map(\.path)).count == manifest.files.count else { throw IPCError.invalidResponse }
        return manifest
    }

    private func read(_ method: String, _ manifest: CoreIPC.Manifest, path: String? = nil) async throws -> Candidate {
        let result: Candidate = try await call(method, Command(id: manifest.id, digest: manifest.digest, path: path))
        guard result.id == manifest.id, result.digest == manifest.digest, result.path == path else { throw IPCError.invalidResponse }
        return result
    }

    public func diff(_ manifest: CoreIPC.Manifest, path: String) async throws -> String {
        guard let diff = try await read("v1.diff", manifest, path: path).diff else { throw IPCError.invalidResponse }
        return diff
    }

    public func evidence(_ manifest: CoreIPC.Manifest) async throws -> CoreIPC.TestEvidence {
        guard let evidence = try await read("v1.evidence", manifest).evidence else { throw IPCError.invalidResponse }
        return evidence
    }

    public func patch(_ manifest: CoreIPC.Manifest) async throws -> String {
        guard let patch = try await read("v1.patch", manifest).patch else { throw IPCError.invalidResponse }
        return patch
    }

    public func decide(_ manifest: CoreIPC.Manifest, accept: Bool) async throws {
        try await submit("decide_candidate", Command(id: manifest.id, digest: manifest.digest, accept: accept))
    }

    public func integrationStatus(_ id: Int64) async throws -> CoreIPC.Integration {
        try await call("v1.integration_status", Command(id: id))
    }
}
