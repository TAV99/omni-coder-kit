import Foundation

// Lead P4 Part A: project-scoped thread search, rename, archive/restore, fork, and pinned
// thread timeline projection (`v1.discovery_list`, `v1.thread_rename`, `v1.thread_archive`,
// `v1.thread_fork`, `v1.thread_timeline`). Wire contract: native/LEAD-CONTINUITY.md.

extension CoreIPC {
    public static let maxThreadTitleBytes = 200
    public static let maxThreadTimelineLimit = 100
    public static let defaultThreadTimelineLimit = 50

    /// Origin pointer recorded on a forked child thread (`origin: {thread, version}`).
    public struct ThreadOrigin: Codable, Sendable, Equatable {
        public let thread: Int64
        public let version: Int64

        public init(thread: Int64, version: Int64) {
            self.thread = thread
            self.version = version
        }
    }

    /// Receipt from `v1.thread_fork`: parent receipt plus the new child thread ID.
    public struct ThreadForkReceipt: Codable, Sendable, Equatable {
        public let thread: Int64
        public let version: Int64
        public let child: Int64
        public let replayed: Bool

        public init(thread: Int64, version: Int64, child: Int64, replayed: Bool) {
            self.thread = thread
            self.version = version
            self.child = child
            self.replayed = replayed
        }
    }

    /// One reference item from `v1.thread_timeline`. Carries no raw chat, answers or dialogue text.
    public struct ThreadTimelineItem: Codable, Sendable, Equatable, Identifiable {
        public let cursor: Int64
        public let at: Date
        public let version: Int64?
        public let state: String?
        public let seq: Int64?
        public let runId: Int64?
        public let kind: String
        public let phase: String?
        public let agent: String?
        public let taskId: String?
        public let turnId: Int64?

        public var id: Int64 { cursor }

        public init(cursor: Int64, at: Date, version: Int64? = nil, state: String? = nil,
                    seq: Int64? = nil, runId: Int64? = nil, kind: String, phase: String? = nil,
                    agent: String? = nil, taskId: String? = nil, turnId: Int64? = nil) {
            self.cursor = cursor
            self.at = at
            self.version = version
            self.state = state
            self.seq = seq
            self.runId = runId
            self.kind = kind
            self.phase = phase
            self.agent = agent
            self.taskId = taskId
            self.turnId = turnId
        }
    }

    /// One page returned by `v1.thread_timeline`. Keep `through` fixed while `hasMore` is true.
    public struct ThreadTimelinePage: Codable, Sendable, Equatable {
        public let thread: Int64
        public let items: [ThreadTimelineItem]
        public let through: Int64
        public let nextAfter: Int64
        public let hasMore: Bool

        public init(thread: Int64, items: [ThreadTimelineItem], through: Int64,
                    nextAfter: Int64, hasMore: Bool) {
            self.thread = thread
            self.items = items
            self.through = through
            self.nextAfter = nextAfter
            self.hasMore = hasMore
        }
    }
}

extension CoreIPC.DiscoverySnapshot {
    /// Typed fork origin when this thread was forked from an earlier parent version.
    public var threadOrigin: CoreIPC.ThreadOrigin? {
        guard let origin, origin != .null,
              let data = try? JSONEncoder().encode(origin) else { return nil }
        return try? RPC.decoder().decode(CoreIPC.ThreadOrigin.self, from: data)
    }

    /// Whether any linked run summary is still active, which blocks `v1.thread_archive`.
    public var hasActiveLinkedRun: Bool {
        (runs ?? []).contains { RunFacts.active($0.status) }
    }
}

/// Pure, testable projection for `v1.thread_timeline` independent of run event sequences and
/// discovery versions. Pins `through` across pages until `hasMore == false`, deduplicates
/// duplicate cursors, flags missing cursor gaps, updates pending discovery versions in place,
/// and preserves task/turn control references.
public struct ThreadTimelineProjection: Sendable, Equatable {
    public let thread: Int64
    /// Fixed upper cursor bound while paging; nil when ready to poll live tail.
    public private(set) var pinnedThrough: Int64?
    /// Cursor to pass as `after` for the next pinned page while `hasMore == true`.
    public private(set) var pinnedNextAfter: Int64 = 0
    /// Highest committed cursor bound after paging completes; used for tail polling without `through`.
    public private(set) var tailCursor: Int64 = 0
    public private(set) var hasMore = false
    /// Deduplicated timeline items ordered ascending by `cursor`.
    public private(set) var items: [CoreIPC.ThreadTimelineItem] = []
    /// Latest known state for each discovery version (updates pending bubbles in place).
    public private(set) var discoveryStates: [Int64: String] = [:]
    /// Count of duplicate cursors seen and coalesced across pages.
    public private(set) var duplicateCursorCount = 0
    /// Missing cursor integers observed inside the contiguous sequence [1...highestCursor], if any.
    public private(set) var missingCursors: [Int64] = []

    private var byCursor: [Int64: CoreIPC.ThreadTimelineItem] = [:]

    public init(thread: Int64) {
        self.thread = thread
    }

    /// Next `(after, through)` arguments to request from `v1.thread_timeline`.
    /// While `hasMore` is true, keeps `through` pinned; otherwise polls after `tailCursor` with `through == nil`.
    public var nextQuery: (after: Int64?, through: Int64?) {
        if hasMore, let bound = pinnedThrough {
            return (pinnedNextAfter > 0 ? pinnedNextAfter : nil, bound)
        }
        return (tailCursor > 0 ? tailCursor : nil, nil)
    }

    /// Control references carrying task and turn identifiers for worker controls.
    public var controlReferences: [CoreIPC.ThreadTimelineItem] {
        let controlKinds: Set<String> = [
            "pause_task", "resume_task", "stop_turn", "cancel_task", "recovery_selected", "worker_answer",
        ]
        return items.filter { controlKinds.contains($0.kind) }
    }

    /// Merges one validated page into the projection. Rejects pages for a different thread,
    /// mismatched pinned `through`, or non-advancing `nextAfter` while `hasMore` is true.
    @discardableResult
    public mutating func apply(_ page: CoreIPC.ThreadTimelinePage) throws -> [CoreIPC.ThreadTimelineItem] {
        guard page.thread == thread else { throw IPCError.invalidResponse }
        if let pinned = pinnedThrough, hasMore {
            guard page.through == pinned else { throw IPCError.invalidResponse }
            guard page.nextAfter >= pinnedNextAfter else { throw IPCError.invalidResponse }
            if page.hasMore {
                guard page.nextAfter > pinnedNextAfter else { throw IPCError.invalidResponse }
            }
        }

        for item in page.items {
            if byCursor[item.cursor] != nil {
                duplicateCursorCount += 1
            }
            byCursor[item.cursor] = item
        }
        items = byCursor.values.sorted { $0.cursor < $1.cursor }

        // Update discovery version states in cursor order so settlements update pending entries in place.
        var states: [Int64: String] = [:]
        for item in items {
            if let version = item.version, let state = item.state {
                states[version] = state
            }
        }
        discoveryStates = states

        // Detect missing cursors inside any received non-empty range.
        if let first = items.first?.cursor, let last = items.last?.cursor, last >= first {
            var gaps: [Int64] = []
            if last - first <= 10_000 {
                for c in first...last where byCursor[c] == nil {
                    gaps.append(c)
                }
            }
            missingCursors = gaps
        } else {
            missingCursors = []
        }

        if page.hasMore {
            pinnedThrough = page.through
            pinnedNextAfter = page.nextAfter
            hasMore = true
        } else {
            tailCursor = max(tailCursor, max(page.through, page.nextAfter))
            pinnedThrough = nil
            pinnedNextAfter = tailCursor
            hasMore = false
        }
        return items
    }
}

extension RustCoreClient {
    struct ThreadRenameParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let title: String
    }

    struct ThreadArchiveParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let archived: Bool
    }

    struct ThreadForkParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let atVersion: Int64
        let title: String
    }

    struct ThreadTimelineParams: Encodable, Sendable {
        let thread: Int64
        let after: Int64?
        let through: Int64?
        let limit: Int?
    }

    // MARK: P4 Part A Capabilities

    public static func supportsThreadRename(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.thread_rename")
    }

    public static func supportsThreadArchive(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.thread_archive")
    }

    public static func supportsThreadFork(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.thread_fork")
    }

    public static func supportsThreadTimeline(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.thread_timeline")
    }

    public static func supportsThreadLibrary(_ health: CoreIPC.Health) -> Bool {
        supportsDiscoveryList(health) && supportsThreadRename(health) && supportsThreadArchive(health)
            && supportsThreadFork(health) && supportsThreadTimeline(health)
    }

    public var supportsThreadRename: Bool { Self.supportsThreadRename(health) }
    public var supportsThreadArchive: Bool { Self.supportsThreadArchive(health) }
    public var supportsThreadFork: Bool { Self.supportsThreadFork(health) }
    public var supportsThreadTimeline: Bool { Self.supportsThreadTimeline(health) }
    public var supportsThreadLibrary: Bool { Self.supportsThreadLibrary(health) }

    /// Core rule for thread titles: non-blank, 1–200 UTF-8 bytes, no control characters.
    public static func validThreadTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, title.utf8.count <= CoreIPC.maxThreadTitleBytes else { return false }
        return !title.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    // MARK: P4 Part A RPC calls

    public func threadRename(thread: Int64, version: Int64, key: String,
                             title: String) async throws -> CoreIPC.DiscoveryReceipt {
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key),
              Self.validThreadTitle(title) else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.DiscoveryReceipt = try await call(
            "v1.thread_rename",
            ThreadRenameParams(thread: thread, version: version, key: key, title: title)
        )
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    public func threadArchive(thread: Int64, version: Int64, key: String,
                              archived: Bool) async throws -> CoreIPC.DiscoveryReceipt {
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key) else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.DiscoveryReceipt = try await call(
            "v1.thread_archive",
            ThreadArchiveParams(thread: thread, version: version, key: key, archived: archived)
        )
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    public func threadFork(thread: Int64, version: Int64, key: String, atVersion: Int64,
                           title: String) async throws -> CoreIPC.ThreadForkReceipt {
        guard thread > 0, version >= 0, atVersion >= 0, atVersion <= version,
              Self.validDiscoveryKey(key), Self.validThreadTitle(title) else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.ThreadForkReceipt = try await call(
            "v1.thread_fork",
            ThreadForkParams(thread: thread, version: version, key: key, atVersion: atVersion, title: title)
        )
        guard receipt.thread == thread, receipt.version >= 1, receipt.child > 0 else {
            throw IPCError.invalidResponse
        }
        return receipt
    }

    public func threadTimeline(thread: Int64, after: Int64? = nil, through: Int64? = nil,
                               limit: Int? = nil) async throws -> CoreIPC.ThreadTimelinePage {
        guard thread > 0,
              after.map({ $0 >= 0 }) ?? true,
              through.map({ $0 >= 0 }) ?? true,
              limit.map({ (1...CoreIPC.maxThreadTimelineLimit).contains($0) }) ?? true else {
            throw IPCError.invalidRequest
        }
        if let after, let through, after > through {
            throw IPCError.invalidRequest
        }
        let page: CoreIPC.ThreadTimelinePage = try await call(
            "v1.thread_timeline",
            ThreadTimelineParams(thread: thread, after: after, through: through, limit: limit)
        )
        let cursors = page.items.map(\.cursor)
        guard page.thread == thread,
              cursors == cursors.sorted(),
              Set(cursors).count == cursors.count,
              after.map({ a in cursors.allSatisfy { $0 > a } }) ?? true,
              through.map({ t in page.through == t && cursors.allSatisfy { $0 <= t } }) ?? true else {
            throw IPCError.invalidResponse
        }
        return page
    }
}
