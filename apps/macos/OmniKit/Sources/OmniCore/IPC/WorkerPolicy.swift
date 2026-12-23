import Foundation

/// Worker fields of protocol v1 (native/WORKER-IPC.md): W4 isolation, W5 worker tools with exact CLI
/// pins, W6 compaction evidence and W7 private artifact receipts. All of them are optional on the wire.

/// Lists keys of a JSON object that a type does not model. With the RPC decoder's snake_case
/// strategy the names arrive converted, which matches Swift coding keys.
enum WireKeys {
    struct Name: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static func unrecognized(in decoder: Decoder, known: [String]) throws -> [String] {
        let names = Set(known)
        return try decoder.container(keyedBy: Name.self).allKeys.map(\.stringValue).filter { !names.contains($0) }.sorted()
    }
}

extension CoreIPC {
    /// W5: the CLI versions approved for worker calls, the call limit per dispatch and the timeout per call.
    public struct WorkerTools: Codable, Sendable, Equatable {
        public static let callsRange = 2...8
        public static let timeoutRange = 1...180
        public static let versionBytes = 64

        /// Provider name to the complete trimmed version a probe reported as pin eligible.
        /// Kept exactly as received and compared by UTF-8 bytes.
        public var versions: [String: String]
        public var maxCalls: Int
        public var timeoutSeconds: Int
        /// Fields this build does not know. Never encoded.
        public internal(set) var unrecognized: [String] = []

        enum CodingKeys: String, CodingKey, CaseIterable { case versions, maxCalls, timeoutSeconds }

        public init(versions: [String: String], maxCalls: Int = 4, timeoutSeconds: Int = 60) {
            self.versions = versions
            self.maxCalls = maxCalls
            self.timeoutSeconds = timeoutSeconds
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            versions = try container.decode([String: String].self, forKey: .versions)
            maxCalls = try container.decode(Int.self, forKey: .maxCalls)
            timeoutSeconds = try container.decode(Int.self, forKey: .timeoutSeconds)
            unrecognized = try WireKeys.unrecognized(in: decoder, known: CodingKeys.allCases.map(\.stringValue))
        }

        /// Core's pin rule: 1 to `maxBytes` UTF-8 bytes, no surrounding white space, no control character.
        public static func validPin(_ version: String, maxBytes: Int = versionBytes) -> Bool {
            (1...max(1, maxBytes)).contains(version.utf8.count)
                && version.trimmingCharacters(in: .whitespacesAndNewlines) == version
                && !version.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }

        public var isValid: Bool {
            !versions.isEmpty && Self.callsRange.contains(maxCalls) && Self.timeoutRange.contains(timeoutSeconds)
                && versions.allSatisfy { Runtime(rawValue: $0.key) != nil && Self.validPin($0.value) }
        }

        /// Exact comparison: canonically equivalent but different byte sequences are different pins.
        public static func == (a: Self, b: Self) -> Bool {
            a.maxCalls == b.maxCalls && a.timeoutSeconds == b.timeoutSeconds && a.unrecognized == b.unrecognized
                && a.versions.count == b.versions.count
                && a.versions.allSatisfy { key, value in b.versions[key].map { Array($0.utf8) == Array(value.utf8) } ?? false }
        }
    }

    /// I2: static worker field support in `v1.health`. Its version is independent of the protocol.
    public struct WorkerCapabilities: Decodable, Sendable, Equatable {
        public struct Limits: Decodable, Sendable, Equatable {
            public let minCalls, maxCalls, minTimeoutSeconds, maxTimeoutSeconds, maxVersionBytes: Int?
            public let minWorkerBytes, maxWorkerBytes, defaultEditorBytes: Int?
            public let artifactFileBytes, artifactTotalBytes, maxEventBytes, maxReviewBytes, maxReplyBytes: Int?
        }

        public static let supportedVersion = 1

        public let version: Int
        /// Sets: order and unfamiliar entries do not matter.
        public let features: Set<String>
        public let providers: Set<String>
        public let limits: Limits

        public init(version: Int, features: Set<String>, providers: Set<String>, limits: Limits) {
            self.version = version
            self.features = features
            self.providers = providers
            self.limits = limits
        }
    }

    /// A completed W7 task or proposal stored its body privately in Core. Only this receipt is visible.
    public struct ArtifactReceipt: Codable, Sendable, Equatable {
        public let sha256: String
        public let bytes: Int
    }

    /// W6: how Core shortened one editing call. Totals elsewhere already include the removed bytes.
    public struct Compaction: Decodable, Sendable, Equatable {
        public struct Range: Decodable, Sendable, Equatable {
            /// One-based operation ordinal.
            public let operation: Int
            public let offset, bytes: Int
        }

        public let originalInputBytes, originalSerializedBytes: Int
        public let omittedOperations: [Int]
        public let omittedRanges: [Range]

        public var omittedBytes: Int { omittedRanges.reduce(0) { $0 + $1.bytes } }
    }
}

extension CoreIPC.Event {
    private struct Receipt: Decodable { let artifact: CoreIPC.ArtifactReceipt? }

    /// The private artifact receipt of a W7 `task_completed` or `proposal` event. Reads only the receipt
    /// fields of the message: source and file contents stay out of the app's state.
    public var artifactReceipt: CoreIPC.ArtifactReceipt? {
        guard kind == "task_completed" || kind == "proposal",
              let receipt = try? RPC.decoder().decode(Receipt.self, from: Data(message.utf8)).artifact,
              receipt.bytes >= 0, receipt.sha256.count == 64, receipt.sha256.allSatisfy(\.isHexDigit) else { return nil }
        return receipt
    }
}

/// What one Core connection can accept for new worker policies. Built from that connection's health,
/// so a reconnect replaces it. Decoding a stored policy never depends on it.
public struct WorkerSupport: Sendable, Equatable {
    public let executionPolicy: Bool
    public let taskWorktrees: Bool
    public let probe: Bool
    /// Nil when omitted, malformed or of an unsupported version.
    public let capabilities: CoreIPC.WorkerCapabilities?
    /// Health carried a capability object this build could not use.
    public let capabilitiesRejected: Bool
    /// Run budget support of this connection. Nil when omitted, malformed or of another version.
    public let runBudgetCapabilities: CoreIPC.RunBudgetCapabilities?
    /// Health carried a run budget object this build could not use.
    public let runBudgetRejected: Bool
    /// Autonomy profiles this connection accepts, in the app's order. Empty from a Core without them.
    public let autonomy: [CoreIPC.Autonomy]

    public init(health: CoreIPC.Health) {
        executionPolicy = RustCoreClient.supportsExecutionPolicy(health)
        taskWorktrees = RustCoreClient.supportsTaskWorktrees(health)
        probe = health.supports("v1.probe")
        let usable = health.workerCapabilities.flatMap { $0.version == CoreIPC.WorkerCapabilities.supportedVersion ? $0 : nil }
        capabilities = health.protocol == 1 ? usable : nil
        capabilitiesRejected = health.workerCapabilitiesMalformed || (health.workerCapabilities != nil && usable == nil)
        let budget = health.runBudgetCapabilities.flatMap { $0.version == CoreIPC.RunBudgetCapabilities.supportedVersion ? $0 : nil }
        runBudgetCapabilities = health.protocol == 1 ? budget : nil
        runBudgetRejected = health.runBudgetCapabilitiesMalformed || (health.runBudgetCapabilities != nil && budget == nil)
        let profiles = health.autonomyCapabilities.flatMap { $0.version == CoreIPC.AutonomyCapabilities.supportedVersion ? $0.profiles : nil } ?? []
        autonomy = health.protocol == 1 && executionPolicy ? CoreIPC.Autonomy.allCases.filter { profiles.contains($0.rawValue) } : []
    }

    /// The method-name checks of builds before I2. No worker capability object.
    public init(executionPolicy: Bool, taskWorktrees: Bool, probe: Bool = false) {
        self.executionPolicy = executionPolicy
        self.taskWorktrees = executionPolicy && taskWorktrees
        self.probe = probe
        capabilities = nil
        capabilitiesRejected = false
        runBudgetCapabilities = nil
        runBudgetRejected = false
        autonomy = []
    }

    public static let none = WorkerSupport(executionPolicy: false, taskWorktrees: false)

    private func has(_ feature: String) -> Bool { capabilities?.features.contains(feature) == true }

    private static func range(_ low: Int?, _ high: Int?, within bound: ClosedRange<Int>) -> ClosedRange<Int>? {
        guard let low, let high else { return nil }
        let lower = max(low, bound.lowerBound), upper = min(high, bound.upperBound)
        return lower <= upper ? lower...upper : nil
    }

    /// Advertised call and timeout bounds, inside Core's own rules. Nil when missing or incoherent.
    public var callsRange: ClosedRange<Int>? {
        capabilities.flatMap { Self.range($0.limits.minCalls, $0.limits.maxCalls, within: CoreIPC.WorkerTools.callsRange) }
    }

    public var timeoutRange: ClosedRange<Int>? {
        capabilities.flatMap { Self.range($0.limits.minTimeoutSeconds, $0.limits.maxTimeoutSeconds, within: CoreIPC.WorkerTools.timeoutRange) }
    }

    public var versionBytes: Int? {
        capabilities?.limits.maxVersionBytes.flatMap { $0 >= 1 ? min($0, CoreIPC.WorkerTools.versionBytes) : nil }
    }

    /// The worker byte limit the person may choose. Core's static range when nothing narrower is advertised.
    public var workerBytesRange: ClosedRange<Int> {
        let bound = CoreIPC.ExecutionPolicy.workerBytesRange
        guard let limits = capabilities?.limits else { return bound }
        return Self.range(limits.minWorkerBytes ?? bound.lowerBound, limits.maxWorkerBytes ?? bound.upperBound, within: bound) ?? bound
    }

    /// Run budget bounds: the advertised ones inside Core v1's. Nil when missing or incoherent.
    public var budgetCallsRange: ClosedRange<Int>? {
        runBudgetCapabilities.flatMap { Self.range($0.minCalls, $0.maxCalls, within: CoreIPC.RunBudget.callsRange) }
    }

    public var budgetRetriesRange: ClosedRange<Int>? {
        runBudgetCapabilities.flatMap { Self.range($0.minAutoRetries, $0.maxAutoRetries, within: CoreIPC.RunBudget.retriesRange) }
    }

    /// Whether this connection may receive a new or resent `run_budget`. Needs the usage report too,
    /// since Core only exposes the counters there.
    public var runBudget: Bool { executionPolicy && budgetCallsRange != nil && budgetRetriesRange != nil }

    /// Why the budget controls are unavailable, or nil when they are offered.
    public var runBudgetNote: String? {
        guard executionPolicy, !runBudget else { return nil }
        return runBudgetRejected ? RunBudgetText.rejected : RunBudgetText.unsupported
    }

    /// CLIs Core accepts a pin for, in the app's order.
    public var pinProviders: [Runtime] {
        Runtime.allCases.filter { capabilities?.providers.contains($0.rawValue) == true }
    }

    /// W4. Requires every method of the existing worktree path and explicit task context.
    public var isolated: Bool { taskWorktrees && has("isolated_workspace") }
    /// W5. Requires a version check the person starts and coherent advertised bounds.
    public var workerTools: Bool {
        isolated && probe && has("worker_tools") && callsRange != nil && timeoutRange != nil
            && versionBytes != nil && !pinProviders.isEmpty
    }
    /// W7. Consent is explicit; omitted or false keeps inline checkpoints.
    public var workerArtifacts: Bool { workerTools && has("worker_artifacts") }
    public var isolatedDefault: Bool { workerArtifacts && has("isolated_default") }
    /// W6 is automatic. This only says whether usage rows may carry compaction details.
    public var contextCompaction: Bool { has("context_compaction") }

    /// Why the newer controls are unavailable on this connection, or nil when all of them are offered.
    public var note: String? {
        guard executionPolicy else { return nil }
        if capabilitiesRejected {
            return "Core gửi thông tin năng lực worker mà bản app này không đọc được, nên không gian cô lập, công cụ worker và artifact riêng bị tắt. Lịch thực thi và worktree Git vẫn dùng được."
        }
        guard capabilities != nil else {
            return "Core này không công bố năng lực worker, nên chỉ có lịch thực thi và worktree Git. Run cũ vẫn đọc được."
        }
        if !isolated { return "Core chưa hỗ trợ không gian cô lập cho tác vụ." }
        if !workerTools { return "Core chưa sẵn sàng công cụ worker (cần worker_tools, v1.probe và giới hạn hợp lệ)." }
        if !workerArtifacts { return "Core chưa hỗ trợ artifact riêng cho tệp lớn." }
        return nil
    }

    /// CLIs whose pins a policy must carry for a team: every editing worker and every named replacement.
    public static func editorProviders(_ team: [CoreIPC.Agent]) -> [Runtime] {
        let workers = team.filter { $0.role == .worker }
        let replacements = Set(workers.flatMap { $0.fallbackWorkers ?? [] })
        let editors = workers.filter { $0.permission == .edit || replacements.contains($0.name) }
        return Runtime.allCases.filter { cli in editors.contains { $0.provider == cli } }
    }

    /// Why this connection must not accept the policy as it stands, in Vietnamese. Empty when it may.
    /// `team` adds the pin coverage check once the editors are known.
    public func issues(_ policy: CoreIPC.ExecutionPolicy, team: [CoreIPC.Agent]? = nil) -> [String] {
        guard executionPolicy else { return ["Core này chưa hỗ trợ lịch thực thi (thiếu v1.execution_report). Tắt lịch thực thi hoặc cập nhật Core."] }
        let unknown = policy.unrepresentable
        guard unknown.isEmpty else {
            return ["Chính sách có thiết lập mà bản app này không hiểu: \(unknown.joined(separator: ", ")). App không duyệt, chạy lại hay gửi lại để không làm đổi chính sách đã lưu."]
        }
        var issues: [String] = []
        if policy.usesWorktrees, !taskWorktrees {
            issues.append("Core này chưa hỗ trợ không gian riêng cho tác vụ (thiếu v1.task_workspaces hoặc v1.task_diff).")
        }
        if policy.isIsolated {
            if !isolated { issues.append("Core này chưa công bố không gian cô lập (isolated_workspace).") }
            if policy.workerContext != .task { issues.append("Không gian cô lập cần ngữ cảnh worker “Chỉ tệp của tác vụ”.") }
        }
        if let bytes = policy.maxWorkerBytes, !workerBytesRange.contains(bytes) {
            issues.append("Giới hạn đầu vào worker phải từ \(ExecutionText.bytes(workerBytesRange.lowerBound)) đến \(ExecutionText.bytes(workerBytesRange.upperBound)).")
        }
        if let tools = policy.workerTools {
            issues += toolIssues(tools, isolated: policy.isIsolated, team: team)
        }
        if policy.usesArtifacts {
            if policy.workerTools == nil { issues.append("Artifact riêng cần bật công cụ worker.") }
            if !workerArtifacts { issues.append("Core này chưa hỗ trợ artifact riêng (worker_artifacts).") }
        }
        if let budget = policy.runBudget {
            issues += budgetIssues(budget)
        }
        if let profile = policy.autonomy, !autonomy.contains(profile) {
            issues.append(AutonomyText.unsupported(profile))
        }
        if issues.isEmpty, !policy.isValid {
            issues.append("Lịch thực thi có giá trị ngoài phạm vi Core chấp nhận.")
        }
        return issues
    }

    /// The requested limits stay as they are: a connection without support refuses, never strips them.
    private func budgetIssues(_ budget: CoreIPC.RunBudget) -> [String] {
        guard runBudget, let calls = budgetCallsRange, let retries = budgetRetriesRange else {
            return [(runBudgetRejected ? RunBudgetText.rejected : RunBudgetText.unsupported)
                    + " Giới hạn đang giữ: \(budget.maxCalls) lượt gọi, \(budget.maxAutoRetries) lần tự thử lại."]
        }
        var issues: [String] = []
        if !calls.contains(budget.maxCalls) {
            issues.append("\(RunBudgetText.callsLabel) phải từ \(calls.lowerBound) đến \(calls.upperBound); đang là \(budget.maxCalls).")
        }
        if !retries.contains(budget.maxAutoRetries) {
            issues.append("\(RunBudgetText.retriesLabel) phải từ \(retries.lowerBound) đến \(retries.upperBound); đang là \(budget.maxAutoRetries).")
        }
        return issues
    }

    private func toolIssues(_ tools: CoreIPC.WorkerTools, isolated policyIsolated: Bool, team: [CoreIPC.Agent]?) -> [String] {
        var issues: [String] = []
        if !policyIsolated { issues.append("Công cụ worker chỉ chạy trong không gian cô lập.") }
        guard workerTools, let calls = callsRange, let timeout = timeoutRange, let bytes = versionBytes else {
            return issues + ["Core này chưa hỗ trợ công cụ worker (cần worker_tools và v1.probe)."]
        }
        if tools.versions.isEmpty { issues.append("Chưa ghim phiên bản CLI nào. Kiểm tra phiên bản rồi chọn ít nhất một CLI.") }
        let accepted = Set(pinProviders.map(\.rawValue))
        for (cli, version) in tools.versions.sorted(by: { $0.key < $1.key }) {
            if !accepted.contains(cli) { issues.append("Core không nhận ghim phiên bản cho \(cli).") }
            if !CoreIPC.WorkerTools.validPin(version, maxBytes: bytes) {
                issues.append("Phiên bản ghim của \(cli) không hợp lệ: cần 1–\(bytes) byte UTF-8, không có khoảng trắng đầu cuối hay ký tự điều khiển.")
            }
        }
        if let version = tools.versions["claude"],
           let issue = WorkerPinCheck.editorIssue(.claude, version),
           team.map({ Self.editorProviders($0).contains(.claude) }) ?? true {
            issues.append(issue)
        }
        if !calls.contains(tools.maxCalls) { issues.append("Số lần gọi mỗi lượt phải từ \(calls.lowerBound) đến \(calls.upperBound).") }
        if !timeout.contains(tools.timeoutSeconds) { issues.append("Thời gian mỗi lần gọi phải từ \(timeout.lowerBound) đến \(timeout.upperBound) giây.") }
        if let team {
            let missing = Self.editorProviders(team).filter { tools.versions[$0.rawValue] == nil }
            if !missing.isEmpty {
                issues.append("Chưa ghim phiên bản cho CLI mà worker sửa tệp hoặc worker thay thế dùng: \(missing.map(\.cliLabel).joined(separator: ", ")).")
            }
        }
        return issues
    }
}

/// One explicit version check, bound to the connection that answered it. Rendering, reconnecting,
/// the passive registry and routing never create one.
public struct WorkerPinCheck: Sendable, Equatable {
    // I5B trials 1–3 reproduced this failure only for the W5 editor. No general version floor.
    static func editorIssue(_ provider: Runtime, _ version: String) -> String? {
        guard provider == .claude, version == "2.1.347 (Claude Code)" || version == "2.1.347" else { return nil }
        return "Claude Code 2.1.347 gặp lỗi khi worker sửa tệp cô lập. Hãy cập nhật CLI, kiểm tra lại và ghim lại. Bản 2.1.353 đã chạy thành công."
    }

    public struct Row: Sendable, Equatable, Identifiable {
        public var editorIssue: String? { available ? WorkerPinCheck.editorIssue(provider, display) : nil }
        public let provider: Runtime
        /// What the probe displays. May be shortened; never use it as a pin.
        public let display: String
        public let detail: String
        public let available: Bool
        /// The complete version, only when Core marked it eligible and it fits the advertised bounds.
        public let pin: String?
        public var id: Runtime { provider }
    }

    /// The health pid of the connection that ran the probe. Another connection discards the check.
    public let pid: Int
    public let rows: [Row]

    public init(pid: Int, providers: [CoreIPC.Provider], support: WorkerSupport) {
        self.pid = pid
        let accepted = Set(support.pinProviders)
        let bytes = support.versionBytes ?? 0
        rows = providers.map { row in
            let eligible = row.available && Self.editorIssue(row.provider, row.version) == nil
                && row.workerPinEligible == true && accepted.contains(row.provider)
                && bytes > 0 && CoreIPC.WorkerTools.validPin(row.version, maxBytes: bytes)
            return Row(provider: row.provider, display: row.version, detail: row.detail, available: row.available,
                       pin: eligible ? row.version : nil)
        }
    }

    public func isCurrent(for health: CoreIPC.Health) -> Bool { health.pid == pid }

    /// Eligible pins, keyed by provider name, exactly as reported.
    public var pins: [String: String] {
        Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.pin.map { (row.provider.rawValue, $0) } })
    }

    /// Whether a saved pin still matches this check byte for byte.
    public func confirms(_ cli: String, _ version: String) -> Bool {
        pins[cli].map { Array($0.utf8) == Array(version.utf8) } ?? false
    }
}

extension Runtime {
    /// The same names as the desktop's `displayName`, for messages built in OmniCore.
    var cliLabel: String {
        switch self {
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        case .agy: "Antigravity CLI"
        }
    }
}

/// Vietnamese wording for worker policies, evidence and refusals.
public enum WorkerText {
    /// Run `error_code` and task failure reasons of W4–W7. Each says what it is not, so a policy
    /// refusal is never read as quota or sign-in, and none suggests an automatic retry.
    public static func failure(_ code: String?) -> String? {
        switch code {
        case "worker_tools_unavailable":
            "CLI của worker không khớp phiên bản đã ghim hoặc không hoàn tất bắt tay công cụ. Đây không phải lỗi hạn mức hay đăng nhập. Kiểm tra phiên bản rồi tạo run mới để duyệt lại; app không tự chạy lại."
        case "worker_tool_denied":
            "Core từ chối một thao tác của worker vì nằm ngoài quyền tệp của tác vụ hoặc neo sửa không khớp. Đây không phải lỗi hạn mức hay đăng nhập. Xem lại quyền và phạm vi rồi duyệt run mới."
        case "worker_tool_limit":
            "Worker dùng hết số lần gọi bạn đã duyệt cho lượt này. Đây không phải lỗi hạn mức hay đăng nhập. Muốn tăng giới hạn, tạo run mới và duyệt lại; app không tự nâng."
        default: nil
        }
    }

    public static func reason(_ code: String) -> String? {
        switch code {
        case "worker_tools_unavailable": "Phiên bản CLI không khớp"
        case "worker_tool_denied": "Thao tác bị từ chối"
        case "worker_tool_limit": "Hết lượt gọi đã duyệt"
        default: nil
        }
    }

    /// Codes that come from the reviewed policy. Retrying the same request cannot raise them.
    /// The run budget codes are local limits too: a retry child gets fresh counters but the same limits.
    public static let policyRefusals: Set<String> = ["worker_tools_unavailable", "worker_tool_denied", "worker_tool_limit",
                                                     "worker_context_limit", "workspace_failed",
                                                     "run_call_limit", "auto_retry_limit"]

    /// Refusals whose way out is a new run with different limits rather than a different schedule.
    public static let limitRefusals: Set<String> = ["worker_context_limit", "run_call_limit", "auto_retry_limit"]

    public static func receipt(_ receipt: CoreIPC.ArtifactReceipt) -> String {
        "Artifact riêng \(ExecutionText.bytes(receipt.bytes)) · SHA-256 \(receipt.sha256.prefix(12))…"
    }

    public static func compaction(_ c: CoreIPC.Compaction) -> String {
        let ops = c.omittedOperations.map(String.init).joined(separator: ", ")
        return "Đã rút gọn: bỏ \(c.omittedOperations.count) thao tác cũ (\(ops)), \(ExecutionText.bytes(c.omittedBytes)) trong \(c.omittedRanges.count) đoạn. Gốc \(ExecutionText.bytes(c.originalSerializedBytes))."
    }

    /// Storage and rollback, kept apart from context and event limits.
    public static func artifactStorage(_ limits: CoreIPC.WorkerCapabilities.Limits?) -> String {
        let file = limits?.artifactFileBytes.map(ExecutionText.bytes) ?? "4 MiB"
        let total = limits?.artifactTotalBytes.map(ExecutionText.bytes) ?? "16 MiB"
        return "Core lưu nội dung lớn trong cơ sở dữ liệu riêng của Core, tối đa \(file) mỗi tệp và \(total) tổng mỗi worker. Dữ liệu này làm thư mục Core lớn lên. Quay lại bản Core cũ cần thư mục Core trước W7."
    }

    public static func eventLimits(_ limits: CoreIPC.WorkerCapabilities.Limits?) -> String {
        let event = limits?.maxEventBytes.map(ExecutionText.bytes) ?? "64 KiB"
        let review = limits?.maxReviewBytes.map(ExecutionText.bytes) ?? "192 KiB"
        let reply = limits?.maxReplyBytes.map(ExecutionText.bytes) ?? "4,0 MiB"
        return "Giới hạn khác vẫn giữ: sự kiện \(event), bằng chứng duyệt \(review), mỗi phản hồi RPC \(reply). Diff có thể không dựng được dù tệp đã được nhận; số tệp vẫn hiển thị."
    }
}
