import Foundation

extension CoreIPC {
    public struct Revision: Decodable, Sendable {
        public let revision, retriesRemaining: Int
        public let changes: [Change]

        public struct Change: Decodable, Sendable {
            public let id, worker: String
            public let dependsOn: [String]?
        }
    }

    public struct TestEvidence: Decodable, Sendable {
        public let test, digest, report: String
        public let base: [String: String]
    }
}

extension CoreIPC.Event {
    private struct TaskReference: Decodable { let id: String; let reason: String? }

    private var task: TaskReference? {
        guard kind.hasPrefix("task_"), kind != "task_graph" else { return nil }
        return try? RPC.decoder().decode(TaskReference.self, from: Data(message.utf8))
    }

    public var taskID: String? { task?.id }
    public var failureReason: String? { kind == "task_failed" ? task?.reason : nil }

    public var revision: CoreIPC.Revision? {
        guard kind == "graph_revised" else { return nil }
        return try? RPC.decoder().decode(CoreIPC.Revision.self, from: Data(message.utf8))
    }

    public var testEvidence: CoreIPC.TestEvidence? {
        guard kind == "tests_passed" else { return nil }
        return try? RPC.decoder().decode(CoreIPC.TestEvidence.self, from: Data(message.utf8))
    }

    /// Activity is a summary. Checkpoints, diagnostic text and proposal bytes
    /// stay out of the default log and its copy action.
    public func activity(in run: CoreIPC.Run) -> LogEntry {
        let actor: LogActor
        if agent == "Core" { actor = .omni }
        else if kind == "integrated" && agent == "Human" { actor = .you }
        else if run.team.contains(where: { $0.name == agent && $0.role == .lead }) { actor = .lead }
        else { actor = .role(name: agent) }

        let category: LogKind = switch kind {
        case "task_failed" where failureReason == "quota": .quota
        case "failed", "worker_failed", "task_failed", "build_failed", "tests_failed", "interrupted": .error
        case "assignments", "task_graph", "replan_requested", "graph_revised", "correction_plan": .plan
        case "assignment", "task_started", "task_reused", "task_completed": .dispatch
        case "review_approved", "review_rejected", "needs_fix", "tests_passed", "build_passed": .check
        case "workspace_merged", "proposal": .proposal
        case "integrated": .approval
        case "awaiting_human": .attention
        default: .run
        }
        let text = [kind, taskID].compactMap { $0 }.joined(separator: " · ")
        return LogEntry(seq: UInt64(clamping: seq), at: at, actor: actor, kind: category, text: text)
    }
}
