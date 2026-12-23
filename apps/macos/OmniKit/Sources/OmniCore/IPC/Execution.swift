import Foundation

/// Wire types for native/LEAD-EXECUTION.md (D scheduling, E context and usage) and
/// native/LEAD-WORKTREES.md (F task worktrees). All fields are additive.
extension CoreIPC {
    /// How Core schedules a reviewed graph. Nil fields take Core's defaults and are never sent.
    /// The whole policy is omitted unless the person opted in; an empty policy means critical path order.
    /// Decoding keeps values this build does not know instead of failing, so stored runs stay readable.
    /// `isRepresentable` then blocks any approval, retry or resubmission that would drop them.
    public struct ExecutionPolicy: Codable, Sendable, Equatable {
        public enum Order: String, Codable, Sendable, CaseIterable { case criticalPath = "critical_path", taskId = "task_id" }
        public enum WorkerContext: String, Codable, Sendable, CaseIterable { case full, task }

        /// `isolated` is W4. A value from a newer Core is kept verbatim and never read as snapshot.
        public enum Workspace: Codable, Sendable, Hashable {
            case snapshot, gitWorktree, isolated
            case unknown(String)

            public static let allCases: [Workspace] = [.snapshot, .gitWorktree, .isolated]

            public init(rawValue: String) {
                switch rawValue {
                case "snapshot": self = .snapshot
                case "git_worktree": self = .gitWorktree
                case "isolated": self = .isolated
                default: self = .unknown(rawValue)
                }
            }

            public var rawValue: String {
                switch self {
                case .snapshot: "snapshot"
                case .gitWorktree: "git_worktree"
                case .isolated: "isolated"
                case .unknown(let value): value
                }
            }

            public var isKnown: Bool {
                if case .unknown = self { return false }
                return true
            }

            public init(from decoder: Decoder) throws {
                self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(rawValue)
            }
        }

        public static let parallelRange = 1...4
        public static let workerBytesRange = 1024...262_144

        public var order: Order?
        public var maxParallel: Int?
        /// Per CLI provider. Empty is the same as absent.
        public var providerLimits: [String: Int]?
        public var workerContext: WorkerContext?
        public var maxWorkerBytes: Int?
        /// Core omits the default snapshot mode; so does the app.
        public var workspace: Workspace?
        /// W5: exact CLI versions and call bounds for isolated editors.
        public var workerTools: WorkerTools?
        /// W7: private artifacts. Only true is ever sent; false keeps inline checkpoints.
        public var workerArtifacts: Bool?
        /// Run budget: one allowance of model calls and automatic retries for the whole run. Nil is
        /// omitted (legacy behavior). An explicit null or malformed object is kept in `unrecognized`.
        public var runBudget: RunBudget?
        /// B1a: how much Core may decide by itself. Nil is omitted and keeps the behaviour without profiles.
        public var autonomy: Autonomy?
        /// Field names, or `name=value` for an unknown order or context, that this build cannot
        /// represent. Kept for explanation only and never encoded.
        public internal(set) var unrecognized: [String] = []

        enum CodingKeys: String, CodingKey, CaseIterable {
            case order, maxParallel, providerLimits, workerContext, maxWorkerBytes, workspace, workerTools, workerArtifacts, runBudget, autonomy
        }

        public init(order: Order? = nil, maxParallel: Int? = nil, providerLimits: [String: Int]? = nil,
                    workerContext: WorkerContext? = nil, maxWorkerBytes: Int? = nil, workspace: Workspace? = nil,
                    workerTools: WorkerTools? = nil, workerArtifacts: Bool? = nil, runBudget: RunBudget? = nil,
                    autonomy: Autonomy? = nil) {
            self.order = order
            self.maxParallel = maxParallel
            self.providerLimits = providerLimits
            self.workerContext = workerContext
            self.maxWorkerBytes = maxWorkerBytes
            self.workspace = workspace
            self.workerTools = workerTools
            self.workerArtifacts = workerArtifacts
            self.runBudget = runBudget
            self.autonomy = autonomy
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var extra = try WireKeys.unrecognized(in: decoder, known: CodingKeys.allCases.map(\.stringValue))
            func lenient<T: RawRepresentable & Decodable>(_ key: CodingKeys, as: T.Type) -> T? where T.RawValue == String {
                guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else { return nil }
                if let value = try? container.decode(T.self, forKey: key) { return value }
                extra.append(key.stringValue + "=" + ((try? container.decode(String.self, forKey: key)) ?? "?"))
                return nil
            }
            order = lenient(.order, as: Order.self)
            workerContext = lenient(.workerContext, as: WorkerContext.self)
            autonomy = lenient(.autonomy, as: Autonomy.self)
            maxParallel = try container.decodeIfPresent(Int.self, forKey: .maxParallel)
            providerLimits = try container.decodeIfPresent([String: Int].self, forKey: .providerLimits)
            maxWorkerBytes = try container.decodeIfPresent(Int.self, forKey: .maxWorkerBytes)
            workspace = try container.decodeIfPresent(Workspace.self, forKey: .workspace)
            workerTools = try container.decodeIfPresent(WorkerTools.self, forKey: .workerTools)
            workerArtifacts = try container.decodeIfPresent(Bool.self, forKey: .workerArtifacts)
            // Strict but never fatal: the run stays readable and the raw value stays visible, while
            // `isRepresentable` blocks every approval, retry or resubmission of it.
            if container.contains(.runBudget) {
                if let budget = try? container.decode(RunBudget.self, forKey: .runBudget) {
                    runBudget = budget
                } else {
                    let raw = (try? container.decode(LooseJSON.self, forKey: .runBudget))?.description ?? "?"
                    extra.append("run_budget=" + raw)
                }
            }
            unrecognized = extra.sorted()
        }

        public var effectiveOrder: Order { order ?? .criticalPath }
        public var effectiveParallel: Int { maxParallel ?? 4 }
        public var effectiveContext: WorkerContext { workerContext ?? .full }
        public var effectiveWorkspace: Workspace { workspace ?? .snapshot }
        /// Core records per-task workspaces for Git worktrees and W4 isolation, and for any mode it may add.
        public var usesWorktrees: Bool { effectiveWorkspace != .snapshot }
        public var isIsolated: Bool { workspace == .isolated }
        public var usesArtifacts: Bool { workerArtifacts == true }

        public func limit(for provider: Runtime) -> Int? { providerLimits?[provider.rawValue] }

        /// What this build cannot show or resend exactly, in words. Empty when every setting is known.
        public var unrepresentable: [String] {
            var items = unrecognized.map { "trường \($0)" }
            if case .unknown(let mode) = effectiveWorkspace { items.append("không gian làm việc \"\(mode)\"") }
            if let tools = workerTools {
                items += tools.unrecognized.map { "worker_tools.\($0)" }
                items += tools.versions.keys.filter { Runtime(rawValue: $0) == nil }.sorted().map { "phiên bản cho CLI \"\($0)\"" }
            }
            if let budget = runBudget { items += budget.unrecognized.map { "run_budget.\($0)" } }
            return items
        }

        public var isRepresentable: Bool { unrepresentable.isEmpty }

        /// Core's static rules. Anything else is refused, so the app never sends it.
        /// Advertised bounds and connection support are checked separately by `WorkerSupport`.
        public var isValid: Bool {
            isRepresentable
                && maxParallel.map(Self.parallelRange.contains) ?? true
                && maxWorkerBytes.map(Self.workerBytesRange.contains) ?? true
                && (providerLimits ?? [:]).allSatisfy { Runtime(rawValue: $0.key) != nil && Self.parallelRange.contains($0.value) }
                && (!isIsolated || workerContext == .task)
                && (workerTools.map { isIsolated && $0.isValid } ?? true)
                && (!usesArtifacts || workerTools != nil)
                && (runBudget?.isValid ?? true)
        }

        /// The exact value sent: an empty provider map, the default snapshot mode and a false artifact flag are dropped.
        public var submitted: ExecutionPolicy {
            var policy = self
            if policy.providerLimits?.isEmpty == true { policy.providerLimits = nil }
            if policy.workspace == .snapshot { policy.workspace = nil }
            if policy.workerArtifacts == false { policy.workerArtifacts = nil }
            return policy
        }

        /// The form Core stores and returns: serde fills order, parallelism, provider limits and context.
        public var normalized: ExecutionPolicy {
            var policy = submitted
            policy.order = effectiveOrder
            policy.maxParallel = effectiveParallel
            policy.providerLimits = providerLimits ?? [:]
            policy.workerContext = effectiveContext
            return policy
        }

        /// Whether Core's returned policy is the one the person reviewed, defaults included.
        public func matchesReview(_ other: ExecutionPolicy?) -> Bool {
            other.map { normalized == $0.normalized } ?? false
        }
    }

    // MARK: E · usage report

    public struct UsageTotals: Decodable, Sendable, Equatable {
        public let calls, errors, blocked: Int
        public let inputBytes, serializedBytes, outputBytes: Int
        public let estimatedInputTokens, estimatedOutputTokens: Int
        public let removedContextBytes: Int

        public static let zero = UsageTotals(calls: 0, errors: 0, blocked: 0, inputBytes: 0, serializedBytes: 0, outputBytes: 0,
                                             estimatedInputTokens: 0, estimatedOutputTokens: 0, removedContextBytes: 0)

        public init(calls: Int, errors: Int, blocked: Int, inputBytes: Int, serializedBytes: Int, outputBytes: Int,
                    estimatedInputTokens: Int, estimatedOutputTokens: Int, removedContextBytes: Int) {
            self.calls = calls
            self.errors = errors
            self.blocked = blocked
            self.inputBytes = inputBytes
            self.serializedBytes = serializedBytes
            self.outputBytes = outputBytes
            self.estimatedInputTokens = estimatedInputTokens
            self.estimatedOutputTokens = estimatedOutputTokens
            self.removedContextBytes = removedContextBytes
        }

        /// Core's accounting: a blocked attempt only counts as blocked; failed calls infer no output.
        public func adding(_ a: UsageAttempt) -> UsageTotals {
            if a.status == "blocked" {
                return UsageTotals(calls: calls, errors: errors, blocked: blocked + 1, inputBytes: inputBytes,
                                   serializedBytes: serializedBytes, outputBytes: outputBytes,
                                   estimatedInputTokens: estimatedInputTokens, estimatedOutputTokens: estimatedOutputTokens,
                                   removedContextBytes: removedContextBytes)
            }
            let output = a.outputBytes ?? 0
            return UsageTotals(calls: calls + 1, errors: errors + (a.status == "error" ? 1 : 0), blocked: blocked,
                               inputBytes: inputBytes + a.inputBytes, serializedBytes: serializedBytes + a.serializedBytes,
                               outputBytes: outputBytes + output,
                               estimatedInputTokens: estimatedInputTokens + (a.inputBytes + 3) / 4,
                               estimatedOutputTokens: estimatedOutputTokens + (output + 3) / 4,
                               removedContextBytes: removedContextBytes + a.removedContextBytes)
        }
    }

    /// One recorded CLI invocation. Counts only: no prompt, source, answer or path.
    public struct UsageAttempt: Decodable, Sendable, Equatable, Identifiable {
        public let seq: Int64
        public let phase, agent, role, provider: String
        /// The requested model. Empty means the CLI's default.
        public let model: String?
        public let taskId: String?
        public let turnId: Int64?
        /// `response`, `error` or `blocked`.
        public let status: String
        public let inputBytes, serializedBytes: Int
        public let outputBytes: Int?
        public let removedContextBytes: Int
        /// W6: present when Core shortened an editing call. The byte totals above already reflect it.
        public let compaction: Compaction?
        public var id: Int64 { seq }
    }

    public struct ExecutionReport: Decodable, Sendable, Equatable {
        public let id: Int64
        /// False for a run without a policy: usage is unknown, not zero.
        public let enabled: Bool
        public let executionPolicy: ExecutionPolicy?
        public let estimator: String
        public let totals: UsageTotals
        public let byRole, byProvider: [String: UsageTotals]
        public let reusedTasks: Int
        public let attempts: [UsageAttempt]
        /// Core's reservation counters, only for a budgeted run. Nil means unknown, never zero.
        public let runBudget: RunBudgetUsage?
        /// The report carried budget counters this build could not read or that were inconsistent.
        public let runBudgetMalformed: Bool

        enum CodingKeys: String, CodingKey {
            case id, enabled, executionPolicy, estimator, totals, byRole, byProvider, reusedTasks, attempts, runBudget
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(Int64.self, forKey: .id)
            enabled = try c.decode(Bool.self, forKey: .enabled)
            let policy = try c.decodeIfPresent(ExecutionPolicy.self, forKey: .executionPolicy)
            executionPolicy = policy
            estimator = try c.decode(String.self, forKey: .estimator)
            totals = try c.decode(UsageTotals.self, forKey: .totals)
            byRole = try c.decode([String: UsageTotals].self, forKey: .byRole)
            byProvider = try c.decode([String: UsageTotals].self, forKey: .byProvider)
            reusedTasks = try c.decode(Int.self, forKey: .reusedTasks)
            attempts = try c.decode([UsageAttempt].self, forKey: .attempts)
            // A bad budget object never hides the rest of the report.
            if c.contains(.runBudget), (try? c.decodeNil(forKey: .runBudget)) == false {
                let usage = try? c.decode(RunBudgetUsage.self, forKey: .runBudget)
                let fits = usage.map { u in u.isCoherent && (policy?.runBudget.map(u.matches) ?? true) } ?? false
                runBudget = fits ? usage : nil
                runBudgetMalformed = !fits
            } else {
                runBudget = nil
                runBudgetMalformed = c.contains(.runBudget)
            }
        }

        /// Task totals from the attempts. The decoder's key strategy would rewrite task IDs used as
        /// `by_task` keys, so the app sums the same attempts with Core's arithmetic instead.
        public var byTask: [(task: String, totals: UsageTotals)] {
            var sums: [String: UsageTotals] = [:]
            for attempt in attempts {
                guard let task = attempt.taskId else { continue }
                sums[task] = (sums[task] ?? .zero).adding(attempt)
            }
            return sums.keys.sorted().map { ($0, sums[$0]!) }
        }
    }

    // MARK: F · task worktrees

    /// One file a task proposed, against the base its private worktree started from.
    public struct WorkspaceFile: Decodable, Sendable, Equatable, Identifiable {
        public enum Kind: String, Decodable, Sendable { case created, modified, unchanged }
        public let path: String
        public let kind: Kind
        /// SHA-256 or "absent".
        public let before, after: String
        public let additions, deletions: Int
        public var id: String { path }
    }

    /// A completed task attempt in its own worktree. Failed attempts have none.
    public struct TaskWorkspace: Decodable, Sendable, Equatable, Identifiable {
        public let seq: Int64
        public let phase, taskId, executor: String
        public let reused: Bool
        public let baseTree, resultTree: String
        public let files: [WorkspaceFile]
        /// W4: digest of the isolated view the task ran in. Absent for Git worktrees.
        public let isolationDigest: String?
        public var id: Int64 { seq }
    }

    public struct TaskWorkspaces: Decodable, Sendable, Equatable {
        public let id: Int64
        /// False in snapshot mode; the list is then empty.
        public let enabled: Bool
        /// In completion order.
        public let items: [TaskWorkspace]
    }

    /// One file's unified diff from a task proposal. Contains source: show it, never log or cache it.
    public struct TaskDiff: Decodable, Sendable {
        public let id, seq: Int64
        public let taskId, path, diff: String
    }
}

extension RustCoreClient {
    private struct RunQuery: Encodable { let id: Int64 }
    private struct DiffQuery: Encodable { let id: Int64; let seq: Int64; let path: String }

    /// Core accepts `execution_policy` only when it offers the report (LEAD-EXECUTION).
    public static func supportsExecutionPolicy(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.execution_report")
    }

    /// `git_worktree` mode and both read methods (LEAD-WORKTREES).
    public static func supportsTaskWorktrees(_ health: CoreIPC.Health) -> Bool {
        supportsExecutionPolicy(health) && ["v1.task_workspaces", "v1.task_diff"].allSatisfy(health.supports)
    }

    public var supportsExecutionPolicy: Bool { Self.supportsExecutionPolicy(health) }
    public var supportsTaskWorktrees: Bool { Self.supportsTaskWorktrees(health) }

    /// Reads the private run journal; never contacts a provider.
    public func executionReport(_ id: Int64) async throws -> CoreIPC.ExecutionReport {
        guard supportsExecutionPolicy else { throw IPCError.unsupported("v1.execution_report") }
        let report: CoreIPC.ExecutionReport = try await call("v1.execution_report", RunQuery(id: id))
        guard report.id == id, report.attempts.allSatisfy({ ["response", "error", "blocked"].contains($0.status) }) else {
            throw IPCError.invalidResponse
        }
        return report
    }

    public func taskWorkspaces(_ id: Int64) async throws -> CoreIPC.TaskWorkspaces {
        guard supportsTaskWorktrees else { throw IPCError.unsupported("v1.task_workspaces") }
        let view: CoreIPC.TaskWorkspaces = try await call("v1.task_workspaces", RunQuery(id: id))
        guard view.id == id, view.enabled || view.items.isEmpty,
              zip(view.items, view.items.dropFirst()).allSatisfy({ $0.seq < $1.seq }) else {
            throw IPCError.invalidResponse
        }
        return view
    }

    /// Source text. Fails closed when the project moved or the task's base changed.
    public func taskDiff(_ id: Int64, seq: Int64, path: String) async throws -> CoreIPC.TaskDiff {
        guard supportsTaskWorktrees else { throw IPCError.unsupported("v1.task_diff") }
        guard seq > 0, !path.isEmpty else { throw IPCError.invalidRequest }
        let diff: CoreIPC.TaskDiff = try await call("v1.task_diff", DiffQuery(id: id, seq: seq, path: path))
        guard diff.id == id, diff.seq == seq, diff.path == path else { throw IPCError.invalidResponse }
        return diff
    }
}

/// Vietnamese wording for the execution controls and the two local error codes.
public enum ExecutionText {
    /// Run `error_code` and task failure reasons introduced by D/E/F. Nil for other codes.
    public static func failure(_ code: String?) -> String? {
        switch code {
        case "worker_context_limit":
            "Đầu vào của worker vượt giới hạn byte bạn đã duyệt. Core từ chối gửi, không phải lỗi hạn mức hay đăng nhập. Sửa giới hạn hoặc phạm vi rồi tạo run mới để duyệt lại; app không tự nâng giới hạn."
        case "service_interrupted":
            "Core đã dừng trước khi run này xong. Xem hoạt động rồi chạy lại hoặc khôi phục; app không tự chạy lại."
        case "workspace_failed":
            "Core không chuẩn bị hoặc không xác minh được không gian riêng của một tác vụ (worktree Git hoặc bản cô lập). Đây không phải lỗi hạn mức hay đăng nhập. Kiểm tra Git của hệ thống và dung lượng thư mục tạm, rồi tạo run mới để duyệt lại."
        default: WorkerText.failure(code) ?? RunBudgetText.failure(code)
        }
    }

    /// Short label for a task failure reason.
    public static func reason(_ code: String) -> String? {
        switch code {
        case "worker_context_limit": "Vượt giới hạn đầu vào"
        case "workspace_failed": "Không gian tác vụ lỗi"
        default: WorkerText.reason(code) ?? RunBudgetText.reason(code)
        }
    }

    public static func order(_ order: CoreIPC.ExecutionPolicy.Order) -> String {
        switch order {
        case .criticalPath: "Chuỗi dài nhất trước"
        case .taskId: "Theo mã tác vụ"
        }
    }

    public static func context(_ context: CoreIPC.ExecutionPolicy.WorkerContext) -> String {
        switch context {
        case .full: "Toàn bộ nguồn đã cấp"
        case .task: "Chỉ tệp của tác vụ"
        }
    }

    public static func workspace(_ workspace: CoreIPC.ExecutionPolicy.Workspace) -> String {
        switch workspace {
        case .snapshot: "Ảnh chụp chung"
        case .gitWorktree: "Worktree Git riêng"
        case .isolated: "Không gian cô lập"
        case .unknown(let mode): "Chế độ lạ \"\(mode)\" (bản app này không hiểu)"
        }
    }

    public static func bytes(_ n: Int) -> String {
        n < 1024 ? "\(n) B" : n < 1_048_576 ? "\((n + 512) / 1024) KiB" : String(format: "%.1f MiB", Double(n) / 1_048_576).replacingOccurrences(of: ".", with: ",")
    }

    /// A limit the person reviews or keeps. `bytes` rounds, which suits measured sizes but hid a reviewed
    /// 9,622-byte limit as "9 KiB". Whole KiB and MiB stay short; any other value shows every byte.
    public static func exactBytes(_ n: Int) -> String {
        if n > 0, n % 1_048_576 == 0 { return "\(n / 1_048_576) MiB" }
        if n > 0, n < 1_048_576, n % 1024 == 0 { return "\(n / 1024) KiB" }
        var digits = String(n.magnitude), groups: [Substring] = []
        while digits.count > 3 { groups.insert(digits.suffix(3), at: 0); digits.removeLast(3) }
        return (n < 0 ? "-" : "") + ([Substring(digits)] + groups).joined(separator: ".") + " byte"
    }
}
