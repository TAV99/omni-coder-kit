import Foundation

/// Wire types for native/LEAD-EXECUTION.md (D scheduling, E context and usage) and
/// native/LEAD-WORKTREES.md (F task worktrees). All fields are additive.
extension CoreIPC {
    /// How Core schedules a reviewed graph. Nil fields take Core's defaults and are never sent.
    /// The whole policy is omitted unless the person opted in; an empty policy means critical path order.
    public struct ExecutionPolicy: Codable, Sendable, Equatable {
        public enum Order: String, Codable, Sendable, CaseIterable { case criticalPath = "critical_path", taskId = "task_id" }
        public enum WorkerContext: String, Codable, Sendable, CaseIterable { case full, task }
        public enum Workspace: String, Codable, Sendable, CaseIterable { case snapshot, gitWorktree = "git_worktree" }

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

        public init(order: Order? = nil, maxParallel: Int? = nil, providerLimits: [String: Int]? = nil,
                    workerContext: WorkerContext? = nil, maxWorkerBytes: Int? = nil, workspace: Workspace? = nil) {
            self.order = order
            self.maxParallel = maxParallel
            self.providerLimits = providerLimits
            self.workerContext = workerContext
            self.maxWorkerBytes = maxWorkerBytes
            self.workspace = workspace
        }

        public var effectiveOrder: Order { order ?? .criticalPath }
        public var effectiveParallel: Int { maxParallel ?? 4 }
        public var effectiveContext: WorkerContext { workerContext ?? .full }
        public var usesWorktrees: Bool { workspace == .gitWorktree }

        public func limit(for provider: Runtime) -> Int? { providerLimits?[provider.rawValue] }

        /// Core's own rules. Anything else is refused, so the app never sends it.
        public var isValid: Bool {
            maxParallel.map(Self.parallelRange.contains) ?? true
                && maxWorkerBytes.map(Self.workerBytesRange.contains) ?? true
                && (providerLimits ?? [:]).allSatisfy { Runtime(rawValue: $0.key) != nil && Self.parallelRange.contains($0.value) }
        }

        /// The exact value sent: an empty provider map and the default snapshot mode are dropped.
        public var submitted: ExecutionPolicy {
            var policy = self
            if policy.providerLimits?.isEmpty == true { policy.providerLimits = nil }
            if policy.workspace == .snapshot { policy.workspace = nil }
            return policy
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

        enum CodingKeys: String, CodingKey {
            case id, enabled, executionPolicy, estimator, totals, byRole, byProvider, reusedTasks, attempts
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
        case "workspace_failed":
            "Core không xác minh được worktree riêng của một tác vụ. Kiểm tra Git của hệ thống và dung lượng thư mục tạm trước khi chạy lại."
        default: nil
        }
    }

    /// Short label for a task failure reason.
    public static func reason(_ code: String) -> String? {
        switch code {
        case "worker_context_limit": "Vượt giới hạn đầu vào"
        case "workspace_failed": "Worktree tác vụ lỗi"
        default: nil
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
        }
    }

    public static func bytes(_ n: Int) -> String {
        n < 1024 ? "\(n) B" : n < 1_048_576 ? "\((n + 512) / 1024) KiB" : String(format: "%.1f MiB", Double(n) / 1_048_576).replacingOccurrences(of: ".", with: ",")
    }
}
