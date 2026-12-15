import Foundation

// P7: one AI Lead conversation per interactive run. Answers are advisory; only versioned
// gate commands can approve or change work.

extension CoreIPC {
    /// `v1.chat` receipt. Accepted means queued, not answered.
    public struct ChatReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let accepted: Bool
        public let messageId: Int
        public let replayed: Bool
    }

    public struct ChatItem: Codable, Sendable, Equatable, Identifiable {
        public let messageId: Int
        public let question: String
        /// Provider text for "answered", safe error text for "failed". Untrusted.
        public let answer: String?
        /// queued, delivered, answered, failed or undelivered.
        public let state: String
        /// The run phase when the question was sent.
        public let phase: String
        public let sentAt: Date
        public let sentSeq: Int64
        public let deliveredAt: Date?
        public let answeredAt: Date?
        public let updatedSeq: Int64
        public let contextMessageIds: [Int]?

        public var id: Int { messageId }
        /// Still waiting for the Lead: may change on a later read.
        public var unresolved: Bool { state == "queued" || state == "delivered" }
    }

    /// One `v1.conversation` page, oldest first.
    public struct Conversation: Codable, Sendable, Equatable {
        public let id: Int64
        public let parent: Int64?
        public let goal, lead, status: String
        public let canSend: Bool
        public let maxMessages, maxTextBytes: Int
        public let throughSeq: Int64
        public let hasMore: Bool
        public let nextBefore: Int?
        public let items: [ChatItem]
    }
}

/// A send whose outcome is unknown. Kept with its key until Core answers, so a retry
/// can never become a second message.
public struct UnsentChat: Codable, Equatable, Sendable {
    public let key: String
    public let text: String
    /// Why the outcome is unknown, in words for the user.
    public var problem: String?
}

/// The merged thread for the displayed run, keyed by message ID.
public struct ChatThread: Codable, Equatable, Sendable {
    public let runID: Int64
    public var parent: Int64?
    public var goal: String
    public var lead: String
    public var status: String
    public var canSend: Bool
    public var maxTextBytes: Int
    public var maxMessages: Int
    /// Oldest first, unique by message ID.
    public private(set) var items: [CoreIPC.ChatItem] = []
    /// Cursor for older pages, pinned to the first page's `through_seq`.
    public private(set) var nextBefore: Int?
    public private(set) var olderThrough: Int64?
    public var unsent: UnsentChat?

    public var hasOlder: Bool { nextBefore != nil }

    public init(page: CoreIPC.Conversation) {
        runID = page.id
        parent = page.parent
        goal = page.goal
        lead = page.lead
        status = page.status
        canSend = page.canSend
        maxTextBytes = page.maxTextBytes
        maxMessages = page.maxMessages
        nextBefore = page.nextBefore
        olderThrough = page.hasMore ? page.throughSeq : nil
        merge(page.items)
    }

    /// The newest page: refreshes run-level facts and every returned row.
    public mutating func mergeLatest(_ page: CoreIPC.Conversation) {
        guard page.id == runID else { return }
        parent = page.parent
        status = page.status
        canSend = page.canSend
        maxTextBytes = page.maxTextBytes
        maxMessages = page.maxMessages
        merge(page.items)
    }

    /// An older page read with `nextBefore` and the pinned `through`.
    public mutating func mergeOlder(_ page: CoreIPC.Conversation) {
        guard page.id == runID else { return }
        nextBefore = page.nextBefore
        merge(page.items)
    }

    /// The same message can arrive from two pages; the later state wins.
    public mutating func merge(_ rows: [CoreIPC.ChatItem]) {
        var byID = Dictionary(uniqueKeysWithValues: items.map { ($0.messageId, $0) })
        for row in rows where row.updatedSeq >= byID[row.messageId]?.updatedSeq ?? .min {
            byID[row.messageId] = row
        }
        items = byID.values.sorted { $0.messageId < $1.messageId }
    }

    /// Unresolved rows the latest page did not cover; read them one by one.
    public func unresolved(outside page: CoreIPC.Conversation) -> [Int] {
        let first = page.items.first?.messageId ?? .max
        return items.filter { $0.unresolved && $0.messageId < first }.map(\.messageId)
    }

    /// A fresh opaque key: ASCII letters, digits and hyphens, well under 80 bytes.
    public static func newKey(run: Int64) -> String {
        "chat-\(run)-\(UUID().uuidString.lowercased())"
    }

    public func fits(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= maxTextBytes && !text.contains("\0")
    }
}

extension RustCoreClient {
    private struct ChatParams: Encodable, Sendable { let id: Int64; let key: String; let text: String }
    private struct Page: Encodable, Sendable { let id: Int64; let before: Int?; let through: Int64?; let limit: Int? }

    /// Queues one question. Repeating the same key and text returns the same receipt.
    public func chat(_ id: Int64, key: String, text: String) async throws -> CoreIPC.ChatReceipt {
        let receipt: CoreIPC.ChatReceipt = try await call("v1.chat", ChatParams(id: id, key: key, text: text))
        guard receipt.id == id, receipt.accepted, receipt.messageId > 0 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// One page of the run's thread. Rows must be ascending and inside the requested bounds.
    public func conversation(_ id: Int64, before: Int? = nil, through: Int64? = nil,
                             limit: Int? = nil) async throws -> CoreIPC.Conversation {
        let page: CoreIPC.Conversation = try await call("v1.conversation",
                                                        Page(id: id, before: before, through: through, limit: limit))
        let ids = page.items.map(\.messageId)
        guard page.id == id, ids == ids.sorted(), Set(ids).count == ids.count,
              before.map({ b in ids.allSatisfy { $0 < b } }) ?? true,
              through.map({ $0 == page.throughSeq }) ?? true,
              page.items.allSatisfy({ $0.updatedSeq <= page.throughSeq }),
              page.hasMore == (page.nextBefore != nil)
        else { throw IPCError.invalidResponse }
        return page
    }
}
