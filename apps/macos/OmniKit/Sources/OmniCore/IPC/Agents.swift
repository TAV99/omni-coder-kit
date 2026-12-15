import Foundation

// P9: one source-free card per delegated task, plus the reviewer. Read-only history:
// a card never authorizes a command; controls resolve against the live snapshot.

extension CoreIPC {
    /// One provider route observation. Skipped means no new CLI process ran.
    public struct AgentObservation: Codable, Sendable, Equatable {
        public let seq: Int64
        public let provider, model, outcome: String
        public let skipped: Bool
        public let elapsedMs: Int64?
    }

    /// One workspace execution of a task, or one review round for the reviewer.
    public struct AgentAttempt: Codable, Sendable, Equatable {
        public let workspaceAttempt, taskAttempt: Int
        public let executor, state: String
        public let reason: String?
        /// Null when unavailable: reviewer rounds, reused checkpoints and legacy records.
        public let turnId: Int64?
        /// Observed route. Null for rehearsal and reused work.
        public let provider, model: String?
        /// From the frozen executor snapshot. An empty model means none was configured.
        public let configuredProvider, configuredModel: String?
        /// The whole controlled turn, pauses included. Null means unknown.
        public let elapsedMs: Int64?
        public let reused: Bool
        public let startedSeq: Int64
        public let finishedSeq: Int64?
        public let observations: [AgentObservation]
    }

    public struct AgentCard: Codable, Sendable, Equatable, Identifiable {
        public let cardId, role: String
        public let taskId: String?
        public let owner, executor, status: String
        public let wave: Int?
        public let dependsOn: [String]
        public let reused: Bool
        public let firstSeq: Int64
        public let attempts: [AgentAttempt]
        /// P13: the graph version that declared this worker card, and its lineage.
        public let graphVersion: Int?
        public let replaces, replacedBy: [String]?

        public var id: String { cardId }
        public var isReviewer: Bool { role == "reviewer" }
    }

    public struct AgentsPage: Codable, Sendable, Equatable {
        public let id: Int64
        public let throughSeq: Int64
        public let lead: String
        public let cards: [AgentCard]
        public let hasMore: Bool
        public let nextAfter: Int64?
    }
}

/// Every card of one run at one upper bound, merged by card ID and ordered by first sequence.
public struct AgentDeck: Codable, Sendable, Equatable {
    public let runID: Int64
    public private(set) var lead: String
    public private(set) var throughSeq: Int64
    public private(set) var cards: [CoreIPC.AgentCard]

    public init(first page: CoreIPC.AgentsPage) {
        runID = page.id
        lead = page.lead
        throughSeq = page.throughSeq
        cards = []
        merge(page)
    }

    /// Pages of another run or another upper bound are ignored. Later state replaces earlier.
    public mutating func merge(_ page: CoreIPC.AgentsPage) {
        guard page.id == runID, page.throughSeq >= throughSeq else { return }
        lead = page.lead
        throughSeq = page.throughSeq
        var byID = Dictionary(cards.map { ($0.cardId, $0) }, uniquingKeysWith: { _, new in new })
        for card in page.cards { byID[card.cardId] = card }
        cards = byID.values.sorted { $0.firstSeq < $1.firstSeq }
    }
}

extension RustCoreClient {
    private struct AgentsParams: Encodable {
        let id: Int64
        let through: Int64?
        let after: Int64?
        let limit: Int?
    }

    /// One page of cards after `after`, pinned to `through` when given.
    public func agents(_ id: Int64, through: Int64? = nil, after: Int64? = nil,
                       limit: Int? = nil) async throws -> CoreIPC.AgentsPage {
        let page: CoreIPC.AgentsPage = try await call("v1.agents", AgentsParams(id: id, through: through, after: after, limit: limit))
        let seqs = page.cards.map(\.firstSeq)
        guard page.id == id, through.map({ $0 == page.throughSeq }) ?? true,
              seqs == seqs.sorted(), Set(seqs).count == seqs.count, Set(page.cards.map(\.cardId)).count == seqs.count,
              seqs.allSatisfy({ $0 > (after ?? 0) && $0 <= page.throughSeq }),
              page.hasMore == (page.nextAfter != nil), page.nextAfter.map({ $0 == seqs.last }) ?? true
        else { throw IPCError.invalidResponse }
        return page
    }

    /// The latest cards: the first page fixes `through_seq`, later pages reuse it.
    public func allAgents(_ id: Int64) async throws -> AgentDeck {
        let first = try await agents(id)
        var deck = AgentDeck(first: first)
        var next = first.nextAfter
        var pages = 1
        while let after = next {
            pages += 1
            guard pages <= 64 else { throw IPCError.invalidCursor }
            let page = try await agents(id, through: first.throughSeq, after: after)
            guard page.nextAfter.map({ $0 > after }) ?? true else { throw IPCError.invalidCursor }
            deck.merge(page)
            next = page.nextAfter
        }
        return deck
    }
}
