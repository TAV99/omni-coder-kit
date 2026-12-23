import Foundation
import OmniCore

/// One reason to call the person back to a run: it waits for them, or it ended.
struct RunCall: Equatable, Identifiable {
    enum Kind: Equatable {
        case plan, correction, recovery, steering, question, result
        case finished, failed, interrupted

        /// Nil while the run works, and after the person ended it themselves.
        /// - Parameters:
        ///   - asks: a worker waits for an answer.
        ///   - ship: Core's state of the result, or nil when the run has nothing to accept.
        init?(status: String, gate: CoreIPC.Gate?, asks: Bool, ship: String?) {
            switch status {
            case "failed": self = .failed
            case "interrupted": self = .interrupted
            case "awaiting_human":
                switch ship {
                case nil: self = .finished
                case "pending_decision": self = .result
                default: return nil
                }
            case _ where RunFacts.active(status):
                switch gate?.kind {
                case "plan": self = .plan
                case "correction": self = .correction
                case "recovery": self = .recovery
                case "steering": self = .steering
                case nil where !asks: return nil
                default: self = .question
                }
            default: return nil
            }
        }

        /// A decision waits until it is made. An ending only has to be seen.
        var isDecision: Bool {
            switch self {
            case .plan, .correction, .recovery, .steering, .question, .result: true
            case .finished, .failed, .interrupted: false
            }
        }

        var title: String {
            switch self {
            case .plan: "Kế hoạch chờ bạn duyệt"
            case .correction: "Reviewer nêu lỗi, chờ bạn quyết định"
            case .recovery: "Một tác vụ bị dừng, chờ bạn chọn cách chạy tiếp"
            case .steering: "Hướng dẫn mới cho tác vụ chờ bạn duyệt"
            case .question: "Đội đang chờ bạn trả lời"
            case .result: "Kết quả chờ bạn xem"
            case .finished: "Run đã xong"
            case .failed: "Run bị lỗi"
            case .interrupted: "Run bị ngắt"
            }
        }
    }

    let run: Int64
    /// Core's canonical project path.
    let project: String
    let goal: String
    let kind: Kind
    /// Changes when the same run needs another decision, such as a new plan version.
    let key: String
    /// Found already waiting when the project opened, so it is counted but not announced.
    var isQuiet = false

    var id: String { "\(run):\(key)" }
    var place: String { URL(filePath: project).lastPathComponent }
    var body: String { RunTitle.short(goal, limit: 80) }
}

/// Reads which runs of a project need the person. Reading starts no work and calls no CLI.
@MainActor
final class RunWatch {
    private var calls: [Int64: RunCall] = [:]
    /// Runs that were still working or waiting at a gate when last read.
    private var open: Set<Int64> = []
    /// The newest run seen in each project, to notice one that began and ended between two reads.
    private var newest: [String: Int64] = [:]
    private var seqs: [Int64: Int64] = [:]

    var isWorking: Bool { !open.isEmpty }

    func read(_ rows: [CoreIPC.Summary], project: String, client: RustCoreClient) async -> [RunCall] {
        let rows = rows.filter { $0.project == project }
        var due: [Int64: Bool] = [:]
        for row in rows {
            if RunFacts.active(row.status) || newest[project].map({ row.id > $0 }) == true { due[row.id] = false }
            // The result it was called for may have been accepted since.
            else if calls[row.id]?.kind == .result, row.throughSeq == nil || row.throughSeq != seqs[row.id] { due[row.id] = false }
        }
        if newest[project] == nil, let last = rows.first, last.status == "awaiting_human" { due[last.id] = true }
        newest[project] = max(newest[project] ?? 0, rows.first?.id ?? 0)
        // A run keeps its call after the window moves to another project.
        for id in open where due[id] == nil { due[id] = false }
        for (id, isQuiet) in due { await read(id, isQuiet: isQuiet, client: client) }
        return calls.values.sorted { $0.run > $1.run }
    }

    /// A failed read keeps what was known. The next pass reads again.
    private func read(_ id: Int64, isQuiet: Bool, client: RustCoreClient) async {
        open.insert(id)
        guard let snapshot = try? await client.snapshot(id) else { return }
        let run = snapshot.run
        var ship: String?
        if run.status == "awaiting_human", run.test != nil, !run.rehearsal, client.health.supports("v1.ship") {
            guard let state = try? await client.ship(id).state else { return }
            ship = state
        }
        if !RunFacts.active(run.status) { open.remove(id) }
        seqs[id] = snapshot.throughSeq
        let asks = snapshot.workerQuestions ?? []
        guard let kind = RunCall.Kind(status: run.status, gate: snapshot.gate, asks: !asks.isEmpty, ship: ship) else {
            calls[id] = nil
            return
        }
        var parts = [run.status]
        if RunFacts.active(run.status) {
            if let gate = snapshot.gate {
                parts = [gate.kind, String(gate.version)] + [gate.taskId, gate.requestId, gate.questionId].compactMap(\.self)
            } else {
                parts = asks.map(\.id).sorted()
            }
        }
        calls[id] = RunCall(run: id, project: run.project, goal: run.goal, kind: kind, key: parts.joined(separator: "|"),
                            isQuiet: isQuiet)
    }
}
