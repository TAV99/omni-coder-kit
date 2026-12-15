import Foundation

// P8: the Lead may ask typed clarification questions before a plan. Answers are private
// local history; they never approve a plan or widen grants.

extension CoreIPC {
    public struct QuestionChoice: Codable, Sendable, Equatable, Identifiable {
        public let id, label: String
        public let recommended: Bool?
    }

    /// One question of a group. `type` is text, single or multiple.
    public struct Question: Codable, Sendable, Equatable, Identifiable {
        public let id, type, label: String
        public let required: Bool
        public let choices: [QuestionChoice]?
        public let allowOther: Bool?

        public var isChoice: Bool { type == "single" || type == "multiple" }
    }

    /// One answer as Core stores it: text, or selections plus an optional custom value.
    public struct QuestionAnswer: Codable, Sendable, Equatable {
        public let id: String
        public let text: String?
        public let selected: [String]?
        public let other: String?

        public init(id: String, text: String? = nil, selected: [String]? = nil, other: String? = nil) {
            self.id = id
            self.text = text
            self.selected = selected
            self.other = other
        }
    }

    /// A group from `v1.questions`. State is open, answered or interrupted.
    public struct QuestionGroup: Codable, Sendable, Equatable, Identifiable {
        public let questionId: String
        public let version: Int
        public let questions: [Question]
        public let openedSeq: Int64
        public let answeredSeq: Int64?
        public let answers: [QuestionAnswer]?
        public let state: String

        public var id: String { questionId }
    }

    public struct QuestionHistory: Codable, Sendable, Equatable {
        public let id: Int64
        public let throughSeq: Int64
        public let groups: [QuestionGroup]
    }

    public struct AnswerReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let questionId: String
        public let version: Int
        public let accepted, replayed: Bool
    }
}

extension CoreIPC.Gate {
    public var isClarification: Bool { kind == "clarification" }

    /// Whether this live gate is exactly the group shown in history.
    public func opens(_ group: CoreIPC.QuestionGroup) -> Bool {
        isClarification && questionId == group.questionId && version == group.version && group.state == "open"
    }
}

extension CoreIPC.QuestionAnswer {
    /// Core's normalized form: question order, then declared choice order. Unknown IDs stay put for Core to refuse.
    public static func normalized(_ answers: [Self], for questions: [CoreIPC.Question]) -> [Self] {
        let order = Dictionary(questions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return answers.enumerated().sorted { a, b in
            (order[a.element.id] ?? Int.max, a.offset) < (order[b.element.id] ?? Int.max, b.offset)
        }.map { _, answer in
            guard let selected = answer.selected,
                  let choices = questions.first(where: { $0.id == answer.id })?.choices?.map(\.id) else { return answer }
            let known = choices.filter(selected.contains)
            guard known.count == selected.count else { return answer }
            return .init(id: answer.id, text: answer.text, selected: known, other: answer.other)
        }
    }
}

/// What the person has entered for one group. Kept per run, question ID and version.
public struct QuestionDraft: Codable, Sendable, Equatable {
    public var text: [String: String] = [:]
    public var selected: [String: Set<String>] = [:]
    public var other: [String: String] = [:]

    public init() {}

    /// Answers in Core's normalized form: question order, declared choice order, omitted when empty.
    public func answers(for questions: [CoreIPC.Question]) -> [CoreIPC.QuestionAnswer] {
        questions.compactMap { q in
            if q.isChoice {
                let chosen = (q.choices ?? []).map(\.id).filter { selected[q.id]?.contains($0) == true }
                let custom = q.allowOther == true ? other[q.id].flatMap { Self.blank($0) ? nil : $0 } : nil
                guard !chosen.isEmpty || custom != nil else { return nil }
                return .init(id: q.id, selected: chosen, other: custom)
            }
            guard let value = text[q.id], !Self.blank(value) else { return nil }
            return .init(id: q.id, text: value)
        }
    }

    /// Problems in Vietnamese. Empty means Core's own checks may accept the answers.
    public func problems(for questions: [CoreIPC.Question]) -> [String] {
        let answers = answers(for: questions)
        var issues: [String] = []
        for q in questions {
            let answer = answers.first { $0.id == q.id }
            if q.required && answer == nil { issues.append("Trả lời “\(q.label)”.") }
            if q.type == "single", let answer, (answer.selected?.count ?? 0) + (answer.other == nil ? 0 : 1) != 1 {
                issues.append("“\(q.label)” chỉ nhận một lựa chọn.")
            }
            for value in [answer?.text, answer?.other].compactMap({ $0 }) where !Self.fits(value) {
                issues.append("Câu trả lời cho “\(q.label)” dài quá 2048 byte hoặc có ký tự không hợp lệ.")
            }
        }
        if let data = try? JSONEncoder().encode(answers), data.count > 16384 {
            issues.append("Cả nhóm câu trả lời dài quá 16 KiB.")
        }
        return issues
    }

    static func blank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    static func fits(_ s: String) -> Bool { s.utf8.count <= 2048 && !s.contains("\0") }
}

/// A submission whose receipt has not been settled. Retried only with the same key and answers.
public struct PendingAnswer: Codable, Sendable, Equatable {
    public let runID: Int64
    public let questionId: String
    public let version: Int
    public let key: String
    public let answers: [CoreIPC.QuestionAnswer]
    public var problem: String?

    public init(runID: Int64, questionId: String, version: Int, key: String, answers: [CoreIPC.QuestionAnswer]) {
        self.runID = runID
        self.questionId = questionId
        self.version = version
        self.key = key
        self.answers = answers
    }
}

extension RustCoreClient {
    private struct HistoryParams: Encodable { let id: Int64; let through: Int64? }
    private struct AnswerParams: Encodable {
        let id: Int64
        let questionId: String
        let version: Int
        let key: String
        let answers: [CoreIPC.QuestionAnswer]
    }

    /// Private question history, ordered by opening event.
    public func questions(_ id: Int64, through: Int64? = nil) async throws -> CoreIPC.QuestionHistory {
        let history: CoreIPC.QuestionHistory = try await call("v1.questions", HistoryParams(id: id, through: through))
        let opened = history.groups.map(\.openedSeq)
        guard history.id == id, through.map({ $0 == history.throughSeq }) ?? true,
              opened == opened.sorted(), Set(opened).count == opened.count,
              history.groups.allSatisfy({ g in
                  g.openedSeq <= history.throughSeq
                      && (g.answeredSeq.map { $0 > g.openedSeq && $0 <= history.throughSeq } ?? true)
                      && (g.state == "answered") == (g.answeredSeq != nil && g.answers != nil)
              })
        else { throw IPCError.invalidResponse }
        return history
    }

    /// Exactly the five fields Core accepts. A replayed receipt means the same answers were already saved.
    public func answerQuestions(_ id: Int64, questionId: String, version: Int, key: String,
                                answers: [CoreIPC.QuestionAnswer]) async throws -> CoreIPC.AnswerReceipt {
        let receipt: CoreIPC.AnswerReceipt = try await call("v1.answer_questions", AnswerParams(
            id: id, questionId: questionId, version: version, key: key, answers: answers))
        guard receipt.id == id, receipt.questionId == questionId, receipt.version == version, receipt.accepted else {
            throw IPCError.invalidResponse
        }
        return receipt
    }
}
