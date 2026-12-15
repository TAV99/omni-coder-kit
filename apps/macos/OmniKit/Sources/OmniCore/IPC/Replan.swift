import Foundation

// P13: the Lead may split, merge or replace unfinished tasks between waves. Core computes and
// freezes the preview; the person accepts or rejects it. Swift never applies a graph locally.

extension CoreIPC {
    /// Accepted structural changes per run. Graph versions run 1...3.
    public static let maxStructuralChanges = 2
    /// The longest request text Core accepts, in UTF-8 bytes.
    public static let maxReplanText = 2048

    public struct ReplanReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let accepted: Bool
        public let requestId: String
        public let replayed: Bool
        /// Decisions only: the effective graph version after the decision.
        public let graphVersion: Int?
    }

    /// One structural request from `v1.replan`. Preview fields exist only once Core produced one.
    public struct ReplanView: Codable, Sendable, Equatable, Identifiable {
        public let id: Int64
        public let requestId: String
        /// The base graph version. A gate matches run, request and this version together.
        public let version: Int?
        /// queued, pending, applied, rejected or expired.
        public let state: String
        public let reason: String?
        public let baseGraphVersion, proposedGraphVersion: Int?
        public let baseDigest, requestDigest, proposalDigest: String?
        public let before: [Assignment]?
        public let beforeEdges: [Edge]?
        public let beforeExecutorOverrides: [String: String]?
        /// Completed checkpoints kept as they are.
        public let retained: [String]?
        /// The proposal needs new grants, roles, tools or tests. Only rejection is allowed.
        public let requiresNewRun: Bool?
        public let tasks: [Assignment]?
        public let afterEdges: [Edge]?
        public let executorOverrides: [String: String]?
        public let remainingWaves: [[String]]?
        public let added, changed, invalidated: [String]?
        /// Removed ID to its fresh successors.
        public let replaced: [String: [String]]?

        public var isOpen: Bool { state == "queued" || state == "pending" }
        public var applicable: Bool { requiresNewRun != true && tasks != nil }
        /// Removed IDs in the order of the current plan.
        public var removed: [String] {
            let map = replaced ?? [:]
            return (before ?? []).map(\.id).filter { map[$0] != nil }
        }
    }

    public enum ReplanDecision: String, Codable, Sendable { case accept, reject }
}

extension CoreIPC.Gate {
    /// P13: Core waits for a decision on a frozen structural preview.
    public var isReplan: Bool { kind == "replan" }
}

/// A structural command whose receipt is unknown, saved per Core home before sending.
/// A proposal has text; a decision has request, version and choice.
public struct PendingReplanCommand: Codable, Sendable, Equatable {
    public let runID: Int64
    public let key: String
    public let text: String?
    public let requestId: String?
    public let version: Int?
    public let decision: CoreIPC.ReplanDecision?
    public var problem: String?

    public var isProposal: Bool { text != nil }

    func matches(text other: String) -> Bool { text == other }
    func matches(requestId other: String, version v: Int, decision d: CoreIPC.ReplanDecision) -> Bool {
        requestId == other && version == v && decision == d
    }
}

/// At most one saved proposal and one saved decision per run, keyed by Core home.
public struct ReplanKeys: Sendable {
    let store: String

    public init(home: String) { store = "omni.native.replan." + home }

    private func slot(_ run: Int64, proposal: Bool) -> String { "\(run)-\(proposal ? "propose" : "decide")" }

    private var all: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:] }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: store) }
    }

    public func pending(for run: Int64, proposal: Bool) -> PendingReplanCommand? {
        all[slot(run, proposal: proposal)].flatMap { try? JSONDecoder().decode(PendingReplanCommand.self, from: $0) }
    }

    /// The saved command when the payload matches; otherwise a new key for the new payload, saved first.
    public func reserveProposal(run: Int64, text: String) -> PendingReplanCommand {
        if let saved = pending(for: run, proposal: true), saved.matches(text: text) { return saved }
        return save(PendingReplanCommand(runID: run, key: "replan-\(run)-" + UUID().uuidString.lowercased(), text: text,
                                         requestId: nil, version: nil, decision: nil))
    }

    public func reserveDecision(run: Int64, requestId: String, version: Int,
                                decision: CoreIPC.ReplanDecision) -> PendingReplanCommand {
        if let saved = pending(for: run, proposal: false),
           saved.matches(requestId: requestId, version: version, decision: decision) { return saved }
        return save(PendingReplanCommand(runID: run, key: "replan-decision-\(run)-" + UUID().uuidString.lowercased(),
                                         text: nil, requestId: requestId, version: version, decision: decision))
    }

    private func save(_ command: PendingReplanCommand) -> PendingReplanCommand {
        all[slot(command.runID, proposal: command.isProposal)] = try? JSONEncoder().encode(command)
        return command
    }

    public func forget(_ run: Int64, proposal: Bool) {
        all[slot(run, proposal: proposal)] = nil
    }
}

extension RustCoreClient {
    private struct ProposeParams: Encodable { let id: Int64; let key: String; let text: String }
    private struct ReplanQuery: Encodable { let id: Int64; let requestId: String }
    private struct DecideParams: Encodable {
        let id: Int64
        let requestId: String
        let version: Int
        let decision: CoreIPC.ReplanDecision
        let key: String
    }

    public static func supportsStructuralReplans(_ health: CoreIPC.Health) -> Bool {
        ["v1.propose_replan", "v1.replan", "v1.decide_replan"].allSatisfy(health.supports)
    }

    /// All three P13 methods. Without them the app never offers structural replanning.
    public var supportsStructuralReplans: Bool { Self.supportsStructuralReplans(health) }

    public var replanKeys: ReplanKeys { ReplanKeys(home: home.standardizedFileURL.path) }

    public static func fitsReplanText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= CoreIPC.maxReplanText
            && !text.contains("\0")
    }

    public func proposeReplan(_ id: Int64, key: String, text: String) async throws -> CoreIPC.ReplanReceipt {
        guard Self.fitsReplanText(text) else { throw IPCError.invalidRequest }
        let r: CoreIPC.ReplanReceipt = try await call("v1.propose_replan", ProposeParams(id: id, key: key, text: text))
        guard r.id == id, r.accepted, !r.requestId.isEmpty else { throw IPCError.invalidResponse }
        return r
    }

    public func replan(_ id: Int64, requestId: String) async throws -> CoreIPC.ReplanView {
        let view: CoreIPC.ReplanView = try await call("v1.replan", ReplanQuery(id: id, requestId: requestId))
        guard view.id == id, view.requestId == requestId,
              ["queued", "pending", "applied", "rejected", "expired"].contains(view.state) else {
            throw IPCError.invalidResponse
        }
        return view
    }

    /// Exactly the five fields Core accepts. A replayed receipt means this decision was already recorded.
    public func decideReplan(_ id: Int64, requestId: String, version: Int, key: String,
                             decision: CoreIPC.ReplanDecision) async throws -> CoreIPC.ReplanReceipt {
        let r: CoreIPC.ReplanReceipt = try await call("v1.decide_replan", DecideParams(
            id: id, requestId: requestId, version: version, decision: decision, key: key))
        guard r.id == id, r.accepted, r.requestId == requestId, r.graphVersion != nil else { throw IPCError.invalidResponse }
        return r
    }
}

/// Vietnamese wording shared by cards, receipts and the timeline.
public enum ReplanText {
    public static func state(_ state: String) -> String {
        switch state {
        case "queued": "đã giữ chỗ, chờ các tác vụ đang chạy xong"
        case "pending": "đang chờ bạn quyết định"
        case "applied": "đã áp dụng"
        case "rejected": "đã từ chối, giữ đồ thị cũ"
        case "expired": "đã hết hạn, giữ đồ thị cũ"
        default: state
        }
    }

    public static func expiry(_ reason: String?) -> String? {
        switch reason {
        case nil: nil
        case "invalid_or_unavailable": "Lead không đưa ra được đề xuất hợp lệ."
        default: reason
        }
    }
}
