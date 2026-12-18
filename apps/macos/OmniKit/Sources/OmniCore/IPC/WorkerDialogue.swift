import Foundation

// Lead P4 Part C: task-bound worker questions (`v1.snapshot.worker_questions`),
// private worker dialogue history (`v1.worker_dialogue`) and durable receipt-backed answers
// (`v1.worker_answer`). Wire contract: native/LEAD-CONTINUITY.md.

extension CoreIPC {
    /// One live pending worker question returned by `v1.snapshot.worker_questions[]`.
    /// Only a pending, unpaused turn of a running job can accept input.
    public struct WorkerQuestionGroup: Codable, Sendable, Equatable, Identifiable {
        public let taskId: String
        public let turnId: Int64
        public let requestId: String
        public let executor: String
        public let questions: [Question]

        public var id: String { Self.storageKey(taskID: taskId, turnID: turnId, requestID: requestId) }

        public static func storageKey(taskID: String, turnID: Int64, requestID: String) -> String {
            "\(taskID):\(turnID):\(requestID)"
        }

        public init(taskId: String, turnId: Int64, requestId: String, executor: String, questions: [Question]) {
            self.taskId = taskId
            self.turnId = turnId
            self.requestId = requestId
            self.executor = executor
            self.questions = questions
        }
    }

    /// One private event returned by `v1.worker_dialogue`. Never copied to Activity or exports.
    public struct WorkerDialogueItem: Codable, Sendable, Equatable, Identifiable {
        public let seq: Int64
        public let kind: String
        public let agent: String
        public let taskId: String
        public let turnId: Int64
        public let requestId: String?
        public let executor: String?
        public let peer: String?
        public let confirmed: Bool?
        public let questions: [Question]?
        public let answers: [QuestionAnswer]?

        public var id: Int64 { seq }

        public init(seq: Int64, kind: String, agent: String, taskId: String, turnId: Int64,
                    requestId: String? = nil, executor: String? = nil, peer: String? = nil,
                    confirmed: Bool? = nil, questions: [Question]? = nil, answers: [QuestionAnswer]? = nil) {
            self.seq = seq
            self.kind = kind
            self.agent = agent
            self.taskId = taskId
            self.turnId = turnId
            self.requestId = requestId
            self.executor = executor
            self.peer = peer
            self.confirmed = confirmed
            self.questions = questions
            self.answers = answers
        }
    }

    /// Result of `v1.worker_dialogue` bounded by run event sequence `throughSeq`.
    public struct WorkerDialoguePage: Codable, Sendable, Equatable {
        public let id: Int64
        public let throughSeq: Int64
        public let items: [WorkerDialogueItem]

        public init(id: Int64, throughSeq: Int64, items: [WorkerDialogueItem]) {
            self.id = id
            self.throughSeq = throughSeq
            self.items = items
        }
    }

    /// Receipt from `v1.worker_answer`.
    public struct WorkerAnswerReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let taskId: String
        public let turnId: Int64
        public let requestId: String
        public let accepted: Bool
        public let replayed: Bool

        public init(id: Int64, taskId: String, turnId: Int64, requestId: String,
                    accepted: Bool, replayed: Bool) {
            self.id = id
            self.taskId = taskId
            self.turnId = turnId
            self.requestId = requestId
            self.accepted = accepted
            self.replayed = replayed
        }
    }

    /// Exact saved `v1.worker_answer` parameters for explicit receipt recovery.
    /// Scoped strictly to `(runID, taskID, turnID, requestID)` so keys never cross attempts.
    public struct WorkerAnswerOutstanding: Codable, Sendable, Equatable, Identifiable {
        public let runID: Int64
        public let taskID: String
        public let turnID: Int64
        public let requestID: String
        public let key: String
        public let answers: [QuestionAnswer]
        /// Safe Vietnamese error wording without interpolating answers or dialogue text.
        public var problem: String?

        public var id: String {
            WorkerQuestionGroup.storageKey(taskID: taskID, turnID: turnID, requestID: requestID)
        }

        public init(runID: Int64, taskID: String, turnID: Int64, requestID: String,
                    key: String, answers: [QuestionAnswer], problem: String? = nil) {
            self.runID = runID
            self.taskID = taskID
            self.turnID = turnID
            self.requestID = requestID
            self.key = key
            self.answers = answers
            self.problem = problem
        }
    }
}

/// Persists uncertain `v1.worker_answer` payloads per Core home and `(runID, taskID, turnID, requestID)`.
/// Never carries a key across attempts or reassignments.
public struct WorkerAnswerKeys: Sendable {
    let store: String

    public init(home: String) { store = "omni.native.workerAnswer." + home }

    private var all: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:] }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: store) }
    }

    private func composite(_ runID: Int64, _ storageKey: String) -> String {
        "\(runID)/\(storageKey)"
    }

    public func pending(for runID: Int64) -> [String: CoreIPC.WorkerAnswerOutstanding] {
        let prefix = "\(runID)/"
        var out: [String: CoreIPC.WorkerAnswerOutstanding] = [:]
        for (k, data) in all where k.hasPrefix(prefix) {
            if let item = try? JSONDecoder().decode(CoreIPC.WorkerAnswerOutstanding.self, from: data) {
                out[item.id] = item
            }
        }
        return out
    }

    public func save(_ item: CoreIPC.WorkerAnswerOutstanding) {
        if let data = try? JSONEncoder().encode(item) {
            all[composite(item.runID, item.id)] = data
        }
    }

    public func forget(runID: Int64, storageKey: String) {
        all[composite(runID, storageKey)] = nil
    }
}

extension RustCoreClient {
    struct WorkerDialogueParams: Encodable, Sendable {
        let id: Int64
        let taskId: String?
        let through: Int64?
    }

    struct WorkerAnswerParams: Encodable, Sendable {
        let id: Int64
        let taskId: String
        let turnId: Int64
        let requestId: String
        let key: String
        let answers: [CoreIPC.QuestionAnswer]
    }

    // MARK: P4 Part C Capabilities

    public static func supportsWorkerDialogue(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.worker_dialogue")
    }

    public static func supportsWorkerAnswer(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.worker_answer")
    }

    public static func supportsWorkerQuestions(_ health: CoreIPC.Health) -> Bool {
        supportsWorkerDialogue(health) && supportsWorkerAnswer(health)
    }

    public var supportsWorkerDialogue: Bool { Self.supportsWorkerDialogue(health) }
    public var supportsWorkerAnswer: Bool { Self.supportsWorkerAnswer(health) }
    public var supportsWorkerQuestions: Bool { Self.supportsWorkerQuestions(health) }

    // MARK: P4 Part C RPC calls

    /// Reads private worker dialogue history bounded by `through` (run event sequence).
    public func workerDialogue(runID: Int64, taskID: String? = nil,
                               through: Int64? = nil) async throws -> CoreIPC.WorkerDialoguePage {
        guard runID > 0, through.map({ $0 >= 0 }) ?? true else { throw IPCError.invalidRequest }
        let page: CoreIPC.WorkerDialoguePage = try await call(
            "v1.worker_dialogue",
            WorkerDialogueParams(id: runID, taskId: taskID, through: through)
        )
        guard page.id == runID else { throw IPCError.invalidResponse }
        return page
    }

    /// Submits validated human answers for one live, unpaused pending worker question turn.
    public func workerAnswer(runID: Int64, taskID: String, turnID: Int64, requestID: String,
                             key: String, answers: [CoreIPC.QuestionAnswer]) async throws -> CoreIPC.WorkerAnswerReceipt {
        guard runID > 0, !taskID.isEmpty, turnID > 0, !requestID.isEmpty,
              Self.validDiscoveryKey(key), !answers.isEmpty else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.WorkerAnswerReceipt = try await call(
            "v1.worker_answer",
            WorkerAnswerParams(
                id: runID, taskId: taskID, turnId: turnID, requestId: requestID, key: key, answers: answers
            )
        )
        guard receipt.id == runID, receipt.taskId == taskID,
              receipt.turnId == turnID, receipt.requestId == requestID else {
            throw IPCError.invalidResponse
        }
        return receipt
    }
}

/// Safe Vietnamese labels for worker dialogue events (no private text leaked into Activity).
public enum WorkerDialogueText {
    public static func eventSummary(_ kind: String, taskID: String?) -> String {
        let task = taskID.map { "tác vụ \($0)" } ?? "tác vụ"
        switch kind {
        case "worker_question": return "Worker hỏi làm rõ ở \(task)"
        case "worker_peer_checked": return "Đồng đội kiểm chứng dẫn chứng cho \(task)"
        case "worker_lead_answer": return "Lead trả lời bằng dẫn chứng cho \(task)"
        case "worker_escalated": return "Cần bạn trả lời câu hỏi của worker ở \(task)"
        case "worker_answer": return "Bạn đã trả lời câu hỏi của worker ở \(task)"
        default: return kind
        }
    }
}
