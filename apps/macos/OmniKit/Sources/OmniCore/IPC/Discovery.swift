import Foundation

// Lead P2: pre-run discovery chat with a single CLI Lead before team, preset or test selection.
// Wire contract: native/LEAD-DISCOVERY.md. Opening, listing and reading spend zero CLI calls;
// sending text or typed answers runs one sandboxed Lead turn.

extension CoreIPC {
    public static let maxDiscoveryTextBytes = 8192
    public static let maxDiscoveryKeyBytes = 80
    public static let discoveryPageLimit = 10
    public static let maxDiscoveryVersion: Int64 = 256

    /// Receipt from `v1.discovery_open` and `v1.discovery_send`.
    public struct DiscoveryReceipt: Codable, Sendable, Equatable {
        public let thread: Int64
        public let version: Int64
        public let replayed: Bool

        public init(thread: Int64, version: Int64, replayed: Bool) {
            self.thread = thread
            self.version = version
            self.replayed = replayed
        }
    }

    /// Receipt from `v1.discovery_cancel`.
    public struct DiscoveryCancelReceipt: Codable, Sendable, Equatable {
        public let thread: Int64
        public let version: Int64
        public let cancelling: Bool

        public init(thread: Int64, version: Int64, cancelling: Bool) {
            self.thread = thread
            self.version = version
            self.cancelling = cancelling
        }
    }

    /// One project thread returned by `v1.discovery_list`.
    public struct DiscoveryThreadSummary: Codable, Sendable, Equatable, Identifiable {
        public let thread: Int64
        public let version: Int64
        public let provider: Runtime
        public let model: String
        /// Absent when the CLI default effort is used, and from Cores before the CLI catalog.
        public var effort: String?
        public let title: String?
        public let archived: Bool?

        public var id: Int64 { thread }
        public var leadRequirement: CoreIPC.LeadRequirement { .init(provider: provider, model: model, effort: effort ?? "") }

        public init(thread: Int64, version: Int64, provider: Runtime, model: String = "",
                    title: String? = nil, archived: Bool? = false) {
            self.thread = thread
            self.version = version
            self.provider = provider
            self.model = model
            self.title = title
            self.archived = archived
        }
    }

    /// Authoritative shared design revision stored on a discovery snapshot (consumed in P3).
    public struct DiscoveryDesign: Codable, Sendable, Equatable {
        public let goal: String
        public let approach: String
        public let acceptance: String
        public let digest: String
    }

    /// Resolved team preview stored on a discovery snapshot (consumed in P3).
    public struct DiscoveryAssembly: Codable, Sendable, Equatable {
        public let preset: String
        public let presetDigest: String
        public let test: String
        public let team: [Agent]
        public let reason: String
        public let goal: String
        public let digest: String
        public let workerQuestions: Bool?
        public let executionPolicy: ExecutionPolicy?
    }

    /// Bounded linked-run summary included in `v1.discovery_read`.
    public struct DiscoveryLinkedRun: Codable, Sendable, Equatable, Identifiable {
        public let id: Int64
        public let status: String
        public let parent: Int64?
        public let goalExcerpt: String
        public let lastTestEvent: String?
        public let lastReviewEvent: String?
    }

    /// One versioned step in `v1.discovery_read`. Unknown states stay readable as read-only.
    public struct DiscoveryEntry: Codable, Sendable, Equatable, Identifiable {
        public static let knownStates: Set<String> = ["pending", "done", "cancelled", "failed", "interrupted"]

        public let version: Int64
        public let op: String
        public let input: JSONValue
        public let output: JSONValue?
        public let state: String
        public let at: Date
        public let runId: Int64?
        /// K1: what Core read for the Lead on this turn. Kept raw so a newer record never hides the turn.
        public var reads: JSONValue? = nil
        /// K3b: who wrote this step. Kept raw so a CLI this build does not know never hides the turn.
        public var lead: JSONValue? = nil

        public var id: Int64 { version }
        public var isPending: Bool { state == "pending" }
        public var isUnknownState: Bool { !Self.knownStates.contains(state) }

        /// User-submitted text for a chat send, if present.
        public var inputText: String? { input["text"]?.string }

        /// Normalized typed answers recorded by Core for an answer turn, if present.
        public var inputAnswers: [QuestionAnswer]? {
            Self.decode(input["answers"])
        }

        /// Untrusted Lead reply text for a settled chat turn, if present.
        public var reply: String? { output?["reply"]?.string }

        /// Typed questions emitted on this turn, if present.
        public var questions: [Question]? {
            Self.decode(output?["questions"])
        }

        /// Safe failure reason code (`quota`, `auth_required`, `invalid_proposal`, etc.).
        public var failureReason: String? { output?["reason"]?.string }

        /// K3a: the numeric API status the CLI reported, and how its process ended. Never provider text.
        public var failureStatus: Int? { output?["exit"]?["api_status"]?.int }
        public var failureExitCode: Int? { output?["exit"]?["code"]?.int }

        private static func decode<T: Decodable>(_ value: JSONValue?) -> T? {
            guard let value, value != .null,
                  let data = try? JSONEncoder().encode(value) else { return nil }
            return try? RPC.decoder().decode(T.self, from: data)
        }
    }

    /// Snapshot and chronological entry page returned by `v1.discovery_read`.
    public struct DiscoverySnapshot: Codable, Sendable, Equatable {
        public let thread: Int64
        public let project: String
        public let provider: Runtime
        public let model: String
        /// Absent from Cores before the CLI catalog; empty is the CLI default.
        public let effort: String?
        public let version: Int64
        public let pending: Bool
        public let hasChat: Bool
        public let questions: [Question]?
        public let design: DiscoveryDesign?
        public let approved: Bool
        public let assembly: DiscoveryAssembly?
        public let runId: Int64?
        public let entries: [DiscoveryEntry]
        public let nextBefore: Int64?
        public let title: String?
        public let archived: Bool?
        public let origin: JSONValue?
        public let runs: [DiscoveryLinkedRun]?
        /// K3b: what the next message will send along. Kept raw like `reads`.
        public var context: JSONValue? = nil

        /// The run this conversation is on: the newest linked one, retries included.
        public var currentRun: Int64? { (runs ?? []).map(\.id).max() ?? runId }

        public var hasUnknownState: Bool { entries.contains(where: \.isUnknownState) }
        public var leadRequirement: CoreIPC.LeadRequirement { .init(provider: provider, model: model, effort: effort ?? "") }
        public var hasPendingQuestions: Bool { !(questions ?? []).isEmpty }
        public var isReadOnly: Bool {
            archived == true || hasUnknownState || version >= CoreIPC.maxDiscoveryVersion
        }

        /// Settled handoff payload for P3. Nil while pending, before any completed chat,
        /// while questions remain open, or when read-only. Never submits a run.
        public var handoff: DiscoveryHandoff? {
            guard !pending, hasChat || design != nil, !hasPendingQuestions, !isReadOnly else { return nil }
            return DiscoveryHandoff(project: project, thread: thread, version: version,
                                    provider: provider, model: model)
        }
    }

    /// Project identity, thread ID and current server version handed from P2 to P3.
    public struct DiscoveryHandoff: Codable, Sendable, Equatable {
        public let project: String
        public let thread: Int64
        public let version: Int64
        public let provider: Runtime
        public let model: String

        public init(project: String, thread: Int64, version: Int64, provider: Runtime, model: String) {
            self.project = project
            self.thread = thread
            self.version = version
            self.provider = provider
            self.model = model
        }
    }
}

// MARK: - On-wire request parameters (omit unused optional fields)

extension RustCoreClient {
    struct DiscoveryOpenParams: Encodable, Sendable {
        let project: String
        let provider: Runtime
        let model: String?
        /// Sent only when chosen: Cores before the CLI catalog reject the field.
        let effort: String?
        let key: String
    }

    struct DiscoveryListParams: Encodable, Sendable {
        let project: String
        let before: Int64?
        let query: String?
        let archived: Bool?
    }

    struct DiscoveryReadParams: Encodable, Sendable {
        let thread: Int64
        let before: Int64?
        let limit: Int?
    }

    struct DiscoverySendTextParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let text: String
        /// The rest only when Core supports them.
        var mode: String? = nil
        var lead: CoreIPC.LeadRequirement? = nil
    }

    struct DiscoverySendAnswersParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let answers: [CoreIPC.QuestionAnswer]
        var mode: String? = nil
        var lead: CoreIPC.LeadRequirement? = nil
    }

    struct DiscoveryCancelParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
    }

    // MARK: Capabilities

    public static func supportsDiscoveryOpen(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.discovery_open")
    }

    public static func supportsDiscoveryList(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.discovery_list")
    }

    public static func supportsDiscoveryRead(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.discovery_read")
    }

    public static func supportsDiscoverySend(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.discovery_send")
    }

    public static func supportsDiscoveryCancel(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.discovery_cancel")
    }

    /// All five P2 discovery methods. When false, ordinary New Run remains available.
    public static func supportsDiscovery(_ health: CoreIPC.Health) -> Bool {
        supportsDiscoveryOpen(health) && supportsDiscoveryList(health) && supportsDiscoveryRead(health)
            && supportsDiscoverySend(health) && supportsDiscoveryCancel(health)
    }

    public var supportsDiscoveryOpen: Bool { Self.supportsDiscoveryOpen(health) }
    public var supportsDiscoveryList: Bool { Self.supportsDiscoveryList(health) }
    public var supportsDiscoveryRead: Bool { Self.supportsDiscoveryRead(health) }
    public var supportsDiscoverySend: Bool { Self.supportsDiscoverySend(health) }
    public var supportsDiscoveryCancel: Bool { Self.supportsDiscoveryCancel(health) }
    public var supportsDiscovery: Bool { Self.supportsDiscovery(health) }

    // MARK: Local validation matching Core's rules

    public static func fitsDiscoveryText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= CoreIPC.maxDiscoveryTextBytes
            && !text.contains("\0")
    }

    public static func validDiscoveryKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= CoreIPC.maxDiscoveryKeyBytes
            && key == key.trimmingCharacters(in: .whitespacesAndNewlines)
            && key.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "_" || $0 == "-"
            }
    }

    public static func validDiscoveryModel(_ model: String) -> Bool {
        model.utf8.count <= 120 && !model.hasPrefix("-")
            && model.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.:[]".unicodeScalars.contains($0))
            }
    }

    // MARK: Five P2 discovery RPC calls

    /// Opens a project-bound discovery thread for one CLI Lead. Local only: spends no CLI calls.
    public func discoveryOpen(project: String, provider: Runtime, model: String? = nil, effort: String? = nil,
                              key: String) async throws -> CoreIPC.DiscoveryReceipt {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedModel = (trimmedModel?.isEmpty == true) ? nil : trimmedModel
        guard project.hasPrefix("/"), Self.validDiscoveryKey(key),
              normalizedModel.map(Self.validDiscoveryModel) ?? true else {
            throw IPCError.invalidRequest
        }
        let normalizedEffort = (effort?.isEmpty ?? true) ? nil : effort
        let params = DiscoveryOpenParams(project: project, provider: provider, model: normalizedModel,
                                         effort: normalizedEffort, key: key)
        let receipt: CoreIPC.DiscoveryReceipt = try await call("v1.discovery_open", params)
        guard receipt.thread > 0, receipt.version >= 0 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Lists up to 50 newest discovery threads for one canonical project. Local only.
    public func discoveryList(project: String, before: Int64? = nil, query: String? = nil,
                              archived: Bool? = nil) async throws -> [CoreIPC.DiscoveryThreadSummary] {
        guard project.hasPrefix("/"), before.map({ $0 > 0 }) ?? true,
              query.map({ $0.utf8.count <= 200 }) ?? true else {
            throw IPCError.invalidRequest
        }
        let params = DiscoveryListParams(project: project, before: before, query: query, archived: archived)
        let rows: [CoreIPC.DiscoveryThreadSummary] = try await call("v1.discovery_list", params)
        let ids = rows.map(\.thread)
        guard ids == ids.sorted(by: >), Set(ids).count == ids.count,
              before.map({ b in ids.allSatisfy { $0 < b } }) ?? true else {
            throw IPCError.invalidResponse
        }
        return rows
    }

    /// Reads the latest snapshot and a chronological page (limit 1–10) strictly before `before`. Local only.
    public func discoveryRead(thread: Int64, before: Int64? = nil,
                              limit: Int? = nil) async throws -> CoreIPC.DiscoverySnapshot {
        guard thread > 0, before.map({ $0 > 0 }) ?? true,
              limit.map({ (1...CoreIPC.discoveryPageLimit).contains($0) }) ?? true else {
            throw IPCError.invalidRequest
        }
        let params = DiscoveryReadParams(thread: thread, before: before, limit: limit)
        let snapshot: CoreIPC.DiscoverySnapshot = try await call("v1.discovery_read", params)
        let versions = snapshot.entries.map(\.version)
        guard snapshot.thread == thread, snapshot.version >= 0,
              versions == versions.sorted(), Set(versions).count == versions.count,
              versions.allSatisfy({ $0 > 0 }),
              before.map({ b in versions.allSatisfy { $0 < b } }) ?? true,
              snapshot.nextBefore.map({ $0 > 1 }) ?? true else {
            throw IPCError.invalidResponse
        }
        return snapshot
    }

    /// Sends one free-text message to the Lead. Runs one sandboxed CLI turn.
    public func discoverySend(thread: Int64, version: Int64, key: String,
                              text: String, options: CoreIPC.TurnOptions? = nil) async throws -> CoreIPC.DiscoveryReceipt {
        try check(options)
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key),
              Self.fitsDiscoveryText(text) else {
            throw IPCError.invalidRequest
        }
        let params = DiscoverySendTextParams(thread: thread, version: version, key: key, text: text,
                                             mode: options?.direct == true ? "direct" : nil, lead: options?.lead)
        let receipt: CoreIPC.DiscoveryReceipt = try await call("v1.discovery_send", params)
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Sends validated typed answers for the active question group. Runs one sandboxed CLI turn.
    public func discoveryAnswer(thread: Int64, version: Int64, key: String,
                                answers: [CoreIPC.QuestionAnswer],
                                options: CoreIPC.TurnOptions? = nil) async throws -> CoreIPC.DiscoveryReceipt {
        try check(options)
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key) else {
            throw IPCError.invalidRequest
        }
        let params = DiscoverySendAnswersParams(thread: thread, version: version, key: key, answers: answers,
                                                mode: options?.direct == true ? "direct" : nil, lead: options?.lead)
        let receipt: CoreIPC.DiscoveryReceipt = try await call("v1.discovery_send", params)
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }

    /// Requests cooperative cancellation of the pending discovery turn at `version`.
    public func discoveryCancel(thread: Int64, version: Int64) async throws -> CoreIPC.DiscoveryCancelReceipt {
        guard thread > 0, version >= 1 else { throw IPCError.invalidRequest }
        let params = DiscoveryCancelParams(thread: thread, version: version)
        let receipt: CoreIPC.DiscoveryCancelReceipt = try await call("v1.discovery_cancel", params)
        guard receipt.thread == thread, receipt.version == version else { throw IPCError.invalidResponse }
        return receipt
    }
}

/// Vietnamese wording for pre-run discovery states and safe failure codes. Never includes user text.
public enum DiscoveryText {
    public static func state(_ state: String) -> String {
        switch state {
        case "pending": "Đang chờ trả lời…"
        case "done": "Đã trả lời"
        case "cancelled": "Đã hủy lượt"
        case "failed": "Không trả lời được"
        case "interrupted": "Bị ngắt khi Core dừng · không tự chạy lại"
        default: "Trạng thái chưa nhận diện (\(state)) · chỉ đọc"
        }
    }

    public static func failure(_ reason: String?) -> String {
        switch reason {
        case "quota": "CLI hết hạn mức (quota). Chờ hồi hạn mức hoặc mở hội thoại với CLI khác."
        case "auth_required": "CLI chưa đăng nhập hoặc hết phiên. Xác thực lại trong terminal rồi thử lại."
        case "invalid_proposal": "Phản hồi của CLI không hợp lệ nên Omni không áp dụng. Bạn có thể gửi lại."
        case "timeout": "CLI quá thời gian phản hồi. Bạn có thể gửi lại khi sẵn sàng."
        case "missing_cli": "Không tìm thấy CLI đã chọn trên máy."
        case "model_unavailable": "Model đã chọn không khả dụng với CLI này."
        case "incomplete": "Phản hồi từ CLI bị dở dang."
        case "credential_refused": "Câu trả lời có vẻ chứa khóa hoặc mật khẩu nên Omni không lưu và không hiện. Gửi lại và nhắc CLI đừng ghi giá trị thật."
        case "refused": "CLI từ chối xử lý yêu cầu này."
        case "access_denied": "Nhà cung cấp từ chối quyền truy cập."
        case "overloaded": "Nhà cung cấp đang quá tải hoặc gặp sự cố."
        case "request_rejected": "Nhà cung cấp không nhận yêu cầu này."
        case "provider_error": "CLI gặp lỗi khi xử lý lượt này."
        case let other?: "Lượt này thất bại (\(other))."
        case nil: "Lượt này thất bại."
        }
    }

    /// Core plans a discovery thread only with a preset whose Lead keeps the thread's CLI and model.
    public static func leadRequirement(_ lead: CoreIPC.LeadRequirement) -> String {
        "Lead của preset phải dùng \(provider(lead.provider)) với model "
            + (lead.model.isEmpty ? "mặc định của CLI" : "“\(lead.model)”")
            + (lead.effort.isEmpty ? "" : " (effort “\(lead.effort)”)") + ", như lúc trao đổi."
    }

    /// The discovery Lead as `CLI · model (effort)`.
    public static func leadLine(_ lead: CoreIPC.LeadRequirement) -> String {
        provider(lead.provider) + (lead.model.isEmpty ? "" : " · \(lead.model)") + (lead.effort.isEmpty ? "" : " (\(lead.effort))")
    }

    /// `CLI · model (effort)`, leaving out what the CLI picks by default.
    public static func agentLine(_ agent: CoreIPC.Agent) -> String {
        let model = agent.model ?? "", effort = agent.effort ?? ""
        return provider(agent.provider) + (model.isEmpty ? "" : " · \(model)") + (effort.isEmpty ? "" : " (\(effort))")
    }

    /// Core's catalog refusals, which name the agent, CLI, model and effort.
    public static func catalogIssue(_ message: String) -> String? {
        func parts(_ prefix: String) -> (agent: String, a: String, b: String)? {
            guard let range = message.range(of: prefix) else { return nil }
            let rest = message[range.upperBound...]
            guard let colon = rest.range(of: ": ") else { return nil }
            let words = rest[colon.upperBound...].split(separator: " ", maxSplits: 1).map(String.init)
            guard words.count == 2 else { return nil }
            return (String(rest[..<colon.lowerBound]), words[0], words[1])
        }
        if let p = parts("Unknown model for ") {
            let cli = Runtime(rawValue: p.a).map(provider) ?? p.a
            return "Model “\(p.b)” của \(p.agent) không có trong danh sách model của \(cli). Mở Cài đặt › CLI và model để quét lại rồi chọn model trong danh sách."
        }
        if let p = parts("Unsupported effort for ") {
            return p.a == "default"
                ? "Model mặc định của CLI không chỉnh được effort (\(p.agent))."
                : "Effort “\(p.b)” không dùng được với model “\(p.a)” của \(p.agent)."
        }
        return nil
    }

    /// Core's language family for a source or test file, by extension; nil for anything else.
    public static func sourceLanguage(_ path: String) -> String? {
        switch (path as NSString).pathExtension.lowercased() {
        case "py": "Python"
        case "js", "mjs", "cjs": "JavaScript"
        case "ts", "tsx", "mts", "cts": "TypeScript"
        case "rs": "Rust"
        default: nil
        }
    }

    /// Core's rule for a team that develops against a test file, said before Core refuses it with
    /// "Develop requires a live CLI-only team" or "Test must be immutable and match the source language".
    public static func developIssue(team: [CoreIPC.Agent], test: String) -> String? {
        guard let language = sourceLanguage(test) else {
            return "Tệp test phải là Python, JavaScript, TypeScript hoặc Rust, ví dụ test.js."
        }
        let editors = team.filter { $0.role == .worker && $0.permission == .edit }
        if editors.isEmpty {
            return "Đội cần ít nhất một worker có quyền “sửa” để viết mã cho tệp test. "
                + "Trong Cài đặt › Đội, đặt Quyền của một worker là “sửa” và điền Tệp chính, ví dụ src/sum.js."
        }
        for editor in editors {
            if editor.editTargets.isEmpty {
                return "\(editor.name) có quyền “sửa” nhưng chưa có Tệp chính. Điền Tệp chính trong Cài đặt › Đội."
            }
            for file in editor.editTargets
            where sourceLanguage(file) != language || file.caseInsensitiveCompare(test) == .orderedSame {
                return "Tệp \(file) của \(editor.name) phải là mã \(language) và khác tệp test \(test)."
            }
        }
        return nil
    }

    public static func provider(_ provider: Runtime) -> String {
        switch provider {
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        case .agy: "Antigravity CLI"
        }
    }
}
