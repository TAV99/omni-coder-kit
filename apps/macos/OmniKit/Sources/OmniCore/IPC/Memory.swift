import Foundation

// P14: reviewed project notes the person chooses for the Lead, and the Lead's latest context budget.
// Core never learns notes by itself; the app never opens SQLite, logs bodies or saves model output.

extension CoreIPC {
    public static let maxNoteBytes = 2048
    public static let maxLeadNotes = 8
    public static let memoryPageLimit = 16

    /// One exact reviewed version. Only these three fields are sent on `v1.start`.
    public struct NoteRef: Codable, Sendable, Equatable, Hashable {
        public let id: Int64
        public let version: Int
        public let digest: String

        public init(id: Int64, version: Int, digest: String) {
            self.id = id
            self.version = version
            self.digest = digest
        }
    }

    public struct Note: Codable, Sendable, Equatable, Identifiable {
        public let id: Int64
        public let version: Int
        public let body, digest: String
        public let originRun: Int64?
        public let updatedAt: Date

        public var ref: NoteRef { NoteRef(id: id, version: version, digest: digest) }
    }

    public struct MemoryPage: Codable, Sendable, Equatable {
        public let project: String
        public let items: [Note]
        public let hasMore: Bool
        public let nextBefore: Int64?
    }

    public struct NoteReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let version: Int
        /// Null for forget.
        public let digest: String?
        public let operation: String
        public let replayed: Bool
    }

    public struct BudgetOmission: Codable, Sendable, Equatable {
        public let noteId, messageId: Int64?
        /// byte_limit, history_bytes, pair_limit or selection_unavailable.
        public let reason: String
    }

    /// The latest attempted Lead prompt, as counts and IDs only. Never the prompt itself.
    public struct ContextBudget: Codable, Sendable, Equatable {
        public let id: Int64
        public let leadNotes: [NoteRef]
        /// unavailable, ready, mandatory_overflow or selection_changed.
        public let status: String
        public let seq: Int64?
        public let phase: String?
        public let messageId: Int64?
        public let provider: String?
        public let limitBytes, promptBytes, serializedBytes: Int?
        public let sections: [String: Int]?
        public let includedNoteIds, includedMessageIds: [Int64]?
        public let omitted: [BudgetOmission]?
        public let estimatedTokens: Int?
        public let estimator: String?

        /// The canonical section order of the contract, then anything newer by name.
        public var orderedSections: [(name: String, bytes: Int)] {
            let known = ["policy", "scoped_inputs", "task_and_goal", "notes", "history", "transport"]
            let all = sections ?? [:]
            return (known.filter { all[$0] != nil } + all.keys.filter { !known.contains($0) }.sorted()).map { ($0, all[$0]!) }
        }
    }
}

/// A note mutation whose receipt is unknown, saved per Core home and project before sending.
public struct PendingNoteCommand: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case save, forget }
    public let kind: Kind
    public let project: String
    public let key: String
    public let body: String?
    public let originRun: Int64?
    /// Update and forget only: the version the person reviewed.
    public let id: Int64?
    public let version: Int?
    public var problem: String?

    func same(as other: PendingNoteCommand) -> Bool {
        kind == other.kind && project == other.project && body == other.body && originRun == other.originRun
            && id == other.id && version == other.version
    }
}

/// One saved mutation per project. A key is reused only for exactly the same command.
public struct NoteKeys: Sendable {
    let store: String

    public init(home: String) { store = "omni.native.notes." + home }

    private var all: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:] }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: store) }
    }

    public func pending(for project: String) -> PendingNoteCommand? {
        all[project].flatMap { try? JSONDecoder().decode(PendingNoteCommand.self, from: $0) }
    }

    public func reserve(_ kind: PendingNoteCommand.Kind, project: String, body: String? = nil, originRun: Int64? = nil,
                        id: Int64? = nil, version: Int? = nil) -> PendingNoteCommand {
        let fresh = PendingNoteCommand(kind: kind, project: project, key: "note-" + UUID().uuidString.lowercased(),
                                       body: body, originRun: originRun, id: id, version: version)
        if let saved = pending(for: project), saved.same(as: fresh) { return saved }
        all[project] = try? JSONEncoder().encode(fresh)
        return fresh
    }

    public func forget(_ project: String) { all[project] = nil }
}

extension RustCoreClient {
    private struct MemoryQuery: Encodable { let project: String; let before: Int64?; let limit: Int? }
    private struct SaveParams: Encodable {
        let project, key, body: String
        let originRun: Int64?
        let id: Int64?
        let version: Int?
    }
    private struct ForgetParams: Encodable { let project: String; let id: Int64; let version: Int; let key: String }
    private struct BudgetQuery: Encodable { let id: Int64 }

    public static func supportsMemory(_ health: CoreIPC.Health) -> Bool {
        ["v1.memory", "v1.save_note", "v1.forget_note", "v1.context_budget"].allSatisfy(health.supports)
    }

    /// All four P14 methods. Without them the app never offers notes or budgets.
    public var supportsMemory: Bool { Self.supportsMemory(health) }

    public var noteKeys: NoteKeys { NoteKeys(home: home.standardizedFileURL.path) }

    public static func fitsNote(_ body: String) -> Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && body.utf8.count <= CoreIPC.maxNoteBytes
            && !body.contains("\0")
    }

    public func memory(project: String, before: Int64? = nil, limit: Int = CoreIPC.memoryPageLimit) async throws -> CoreIPC.MemoryPage {
        guard (1...32).contains(limit), before.map({ $0 > 0 }) ?? true else { throw IPCError.invalidRequest }
        let page: CoreIPC.MemoryPage = try await call("v1.memory", MemoryQuery(project: project, before: before, limit: limit))
        let ids = page.items.map(\.id)
        guard page.project == project, ids == ids.sorted(by: >), page.items.allSatisfy({ $0.version >= 1 }),
              !page.hasMore || page.nextBefore != nil else { throw IPCError.invalidResponse }
        return page
    }

    /// Create when id and version are nil; otherwise update that exact version with the full body.
    public func saveNote(project: String, key: String, body: String, originRun: Int64?, id: Int64?, version: Int?) async throws -> CoreIPC.NoteReceipt {
        guard Self.fitsNote(body), (id == nil) == (version == nil) else { throw IPCError.invalidRequest }
        let r: CoreIPC.NoteReceipt = try await call("v1.save_note", SaveParams(
            project: project, key: key, body: body, originRun: originRun, id: id, version: version))
        guard r.operation != "forget", r.digest?.count == 64, id.map({ $0 == r.id }) ?? true else { throw IPCError.invalidResponse }
        return r
    }

    public func forgetNote(project: String, id: Int64, version: Int, key: String) async throws -> CoreIPC.NoteReceipt {
        let r: CoreIPC.NoteReceipt = try await call("v1.forget_note", ForgetParams(project: project, id: id, version: version, key: key))
        guard r.id == id, r.operation == "forget", r.digest == nil else { throw IPCError.invalidResponse }
        return r
    }

    public func contextBudget(_ id: Int64) async throws -> CoreIPC.ContextBudget {
        let budget: CoreIPC.ContextBudget = try await call("v1.context_budget", BudgetQuery(id: id))
        guard budget.id == id, ["unavailable", "ready", "mandatory_overflow", "selection_changed"].contains(budget.status)
            || !budget.status.isEmpty else { throw IPCError.invalidResponse }
        return budget
    }
}

/// The notes of one canonical project directory, paged newest first, with keyed mutations.
/// Drafts belong to the editor: a stale version refreshes the list and leaves the text alone.
@MainActor
@Observable
public final class ProjectMemory {
    public let project: String
    @ObservationIgnored let client: RustCoreClient
    public private(set) var notes: [CoreIPC.Note] = []
    public private(set) var hasMore = false
    public private(set) var loaded = false
    public private(set) var pending: PendingNoteCommand?
    /// The last read or mutation problem, in words for the person.
    public var problem: String?
    @ObservationIgnored private var nextBefore: Int64?

    public init(client: RustCoreClient, project: String) {
        self.client = client
        self.project = project
        pending = client.noteKeys.pending(for: project).map {
            var saved = $0
            saved.problem = "Không rõ Core đã ghi thay đổi này chưa. Gửi lại đúng nội dung hoặc bỏ nó."
            return saved
        }
    }

    public func refresh() async {
        do {
            let page = try await client.memory(project: project)
            notes = page.items
            hasMore = page.hasMore
            nextBefore = page.nextBefore
            loaded = true
            problem = nil
        } catch {
            problem = Self.words(error, read: true)
        }
    }

    public func loadMore() async {
        guard hasMore, let nextBefore else { return }
        do {
            let page = try await client.memory(project: project, before: nextBefore)
            notes += page.items.filter { note in !notes.contains { $0.id == note.id } }
            hasMore = page.hasMore
            self.nextBefore = page.nextBefore
        } catch {
            problem = Self.words(error, read: true)
        }
    }

    /// Saves reviewed text. Pass the note being edited to update its exact version.
    @discardableResult
    public func save(_ body: String, originRun: Int64?, editing note: CoreIPC.Note? = nil) async -> CoreIPC.NoteReceipt? {
        guard RustCoreClient.fitsNote(body) else {
            problem = "Ghi chú trống, có ký tự NUL hoặc dài quá \(CoreIPC.maxNoteBytes) byte UTF-8."
            return nil
        }
        return await send(client.noteKeys.reserve(.save, project: project, body: body, originRun: originRun,
                                                  id: note?.id, version: note?.version))
    }

    @discardableResult
    public func forget(_ note: CoreIPC.Note) async -> CoreIPC.NoteReceipt? {
        await send(client.noteKeys.reserve(.forget, project: project, id: note.id, version: note.version))
    }

    /// Resends exactly the saved command with its saved key.
    @discardableResult
    public func resend() async -> CoreIPC.NoteReceipt? {
        guard let pending else { return nil }
        return await send(pending)
    }

    public func discardPending() {
        client.noteKeys.forget(project)
        pending = nil
    }

    private func send(_ command: PendingNoteCommand) async -> CoreIPC.NoteReceipt? {
        if let pending, pending.key != command.key {
            problem = "Còn một thay đổi chưa rõ đã tới Core chưa. Gửi lại hoặc bỏ nó trước."
            return nil
        }
        var sending = command
        sending.problem = nil
        pending = sending
        do {
            let receipt: CoreIPC.NoteReceipt = switch command.kind {
            case .save:
                try await client.saveNote(project: project, key: command.key, body: command.body ?? "",
                                          originRun: command.originRun, id: command.id, version: command.version)
            case .forget:
                try await client.forgetNote(project: project, id: command.id ?? 0, version: command.version ?? 0, key: command.key)
            }
            client.noteKeys.forget(project)
            pending = nil
            problem = nil
            await refresh()
            return receipt
        } catch IPCError.remote(_, let message) {
            client.noteKeys.forget(project)
            pending = nil
            await refresh()
            problem = "Core từ chối: \(message). Danh sách đã được làm mới; bản nháp của bạn vẫn giữ nguyên."
            return nil
        } catch {
            pending?.problem = "Không rõ Core đã ghi thay đổi này chưa. Gửi lại đúng nội dung hoặc bỏ nó."
            return nil
        }
    }

    static func words(_ error: Error, read: Bool) -> String {
        if case IPCError.remote(_, let message) = error {
            return read ? "Không đọc được ghi chú của dự án: \(message). Thư mục có thể đã bị di chuyển hoặc thay; Core không tự gắn lại."
                : message
        }
        return "Không kết nối được Core."
    }
}

/// Words for notes and budgets. Never includes note bodies.
public enum MemoryText {
    /// The fixed request the draft action sends through ordinary keyed chat.
    public static let draftRequest = "Draft a concise project note for my review from this conversation. Include only confirmed decisions. Omit secrets and private note text. Do not save it."

    /// A local hint only. Core screens credentials itself and may still refuse.
    public static func credentialWarning(_ body: String) -> String? {
        let lower = body.lowercased()
        let markers = ["password", "passwd", "secret=", "api_key", "apikey", "api-key", "token=", "bearer ", "private key",
                       "-----begin", "sk-", "ghp_", "xoxb-", "akia"]
        return markers.contains(where: lower.contains)
            ? "Có vẻ có mật khẩu, khoá hay token. Đừng lưu bí mật vào ghi chú: Core sẽ từ chối và Lead có thể gửi nó cho nhà cung cấp."
            : nil
    }

    public static func status(_ status: String) -> String {
        switch status {
        case "unavailable": "Chưa có số liệu"
        case "ready": "Vừa giới hạn"
        case "mandatory_overflow": "Phần bắt buộc quá lớn"
        case "selection_changed": "Ghi chú đã chọn đã đổi"
        default: status
        }
    }

    public static func explanation(_ status: String) -> String {
        switch status {
        case "unavailable": "Core chưa ghi ngân sách nào cho Lead của run này (diễn tập hoặc run cũ)."
        case "ready": "Lời nhắc gửi Lead vừa giới hạn 256 KiB. Nhà cung cấp vẫn có thể lỗi."
        case "mandatory_overflow": "Chỉ riêng chính sách, đầu vào trong phạm vi và yêu cầu hiện tại đã quá giới hạn. Core không gọi CLI. Thu hẹp phạm vi hoặc yêu cầu trong một run mới."
        case "selection_changed": "Một ghi chú đã chọn bị sửa hoặc xoá nên Core chặn lượt Lead tiếp theo. Xem lại ghi chú và tạo run mới với lựa chọn mới."
        default: status
        }
    }

    public static func section(_ name: String) -> String {
        switch name {
        case "policy": "Chính sách"
        case "scoped_inputs": "Đầu vào trong phạm vi"
        case "task_and_goal": "Yêu cầu và mục tiêu"
        case "notes": "Ghi chú"
        case "history": "Lịch sử hỏi đáp"
        case "transport": "Phong bì CLI"
        default: name
        }
    }

    public static func omission(_ reason: String) -> String {
        switch reason {
        case "byte_limit": "vượt giới hạn byte"
        case "history_bytes": "lịch sử quá 32 KiB"
        case "pair_limit": "quá 12 lượt hỏi đáp"
        case "selection_unavailable": "ghi chú không còn đọc được"
        default: reason
        }
    }

    public static func bytes(_ count: Int) -> String {
        count < 1024 ? "\(count) B" : String(format: "%.1f KiB", Double(count) / 1024)
    }
}
