import Foundation

// Lead P4 Part B: passive provider inventory (`v1.provider_registry`) and reviewable
// preference routing (`v1.team_route`). Zero provider launches on inventory reads.
// Wire contract: native/LEAD-CONTINUITY.md.

extension CoreIPC {
    public static let maxRoutingSpecialties = 12
    public static let maxRoutingPathsPerRule = 12

    /// Passive target profile returned inside `v1.provider_registry`.
    /// Distinguishes configured options, observed past outcomes and unknown availability.
    public struct ProviderTarget: Codable, Sendable, Equatable {
        public let provider: Runtime
        public let model: String
        public let installed: Bool
        public let authEvidence: String
        public let authAt: Date?
        public let quota: QuotaObservation?
        public let responses: Int
        public let failures: Int
        public let elapsedMs: Int
        public let lastOutcome: String?
        public let lastAt: Date?
        public let leadPreview: Bool
        public let blocked: String?

        public var isDefaultModel: Bool { model.isEmpty }
        public var hasObservations: Bool { responses > 0 || failures > 0 || authAt != nil || quota != nil }
    }

    /// One configured agent profile in `v1.provider_registry`.
    public struct ProviderProfile: Codable, Sendable, Equatable, Identifiable {
        public let name: String
        public let role: Role
        public let permission: Permission
        public let scope: String
        public let edit: [String]
        public let create: [String]
        public let shared: [String]
        public let primary: ProviderTarget
        public let fallbackWorkers: [String]
        public let fallbackClis: [ProviderTarget]

        public var id: String { name }

        /// All write-capable paths configured on this profile (excluding read-only scope).
        public var configuredWritePaths: [String] {
            var paths: [String] = []
            if permission == .edit, !scope.isEmpty { paths.append(scope) }
            paths.append(contentsOf: edit)
            paths.append(contentsOf: create)
            paths.append(contentsOf: shared)
            return Array(Set(paths)).sorted()
        }
    }

    /// Result of `v1.provider_registry`. Pure local read; grants no authority to launch a worker.
    public struct ProviderRegistry: Codable, Sendable, Equatable {
        public let thread: Int64
        public let preset: String
        public let leadMatches: Bool
        public let localTools: String
        public let providerTools: Bool
        public let sampleLimit: Int
        public let structuredOutput: String
        public let profiles: [ProviderProfile]
    }

    /// One specialty routing rule submitted on `v1.team_route`.
    public struct TeamRouteRule: Codable, Sendable, Equatable, Identifiable {
        public var specialty: String
        public var prefer: [String]
        public var paths: [String]?

        public var id: String { specialty }

        public init(specialty: String, prefer: [String], paths: [String]? = nil) {
            self.specialty = specialty
            self.prefer = prefer
            self.paths = paths
        }

        /// Omits empty `paths` on the wire to match Core's compact schema.
        public var normalized: TeamRouteRule {
            let trimmedSpecialty = specialty.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanedPaths = (paths ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return TeamRouteRule(
                specialty: trimmedSpecialty,
                prefer: prefer,
                paths: cleanedPaths.isEmpty ? nil : cleanedPaths
            )
        }
    }
}

extension RustCoreClient {
    struct ProviderRegistryParams: Encodable, Sendable {
        let thread: Int64
        let preset: String
    }

    struct TeamRouteParams: Encodable, Sendable {
        let thread: Int64
        let version: Int64
        let key: String
        let preset: String
        let test: String
        let routing: [CoreIPC.TeamRouteRule]
        let workerQuestions: Bool?
        let executionPolicy: CoreIPC.ExecutionPolicy?
        var lead: CoreIPC.TeamLead? = nil
    }

    // MARK: P4 Part B Capabilities

    public static func supportsProviderRegistry(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.provider_registry")
    }

    public static func supportsTeamRoute(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.team_route")
    }

    public var supportsProviderRegistry: Bool { Self.supportsProviderRegistry(health) }
    public var supportsTeamRoute: Bool { Self.supportsTeamRoute(health) }

    // MARK: P4 Part B RPC calls

    /// Passive local inventory of a saved preset and past linked-run observations. Zero CLI launches.
    public func providerRegistry(thread: Int64, preset: String) async throws -> CoreIPC.ProviderRegistry {
        let trimmed = preset.trimmingCharacters(in: .whitespacesAndNewlines)
        guard thread > 0, !trimmed.isEmpty else { throw IPCError.invalidRequest }
        let registry: CoreIPC.ProviderRegistry = try await call(
            "v1.provider_registry",
            ProviderRegistryParams(thread: thread, preset: trimmed)
        )
        guard registry.thread == thread, registry.preset == trimmed else { throw IPCError.invalidResponse }
        return registry
    }

    /// Deterministic local preference routing over a saved preset. Creates no new grants and runs no CLI.
    public func teamRoute(thread: Int64, version: Int64, key: String, preset: String, test: String,
                          routing: [CoreIPC.TeamRouteRule], workerQuestions: Bool = false,
                          executionPolicy: CoreIPC.ExecutionPolicy? = nil,
                          lead: CoreIPC.TeamLead? = nil) async throws -> CoreIPC.DiscoveryReceipt {
        try check(.init(teamLead: lead))
        let normalizedRules = routing.map(\.normalized)
        let specialties = normalizedRules.map { $0.specialty.lowercased() }
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key),
              !preset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !test.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...CoreIPC.maxRoutingSpecialties).contains(normalizedRules.count),
              Set(specialties).count == specialties.count,
              normalizedRules.allSatisfy({ rule in
                  !rule.specialty.isEmpty && !rule.prefer.isEmpty
                      && Set(rule.prefer).count == rule.prefer.count
                      && (rule.paths?.count ?? 0) <= CoreIPC.maxRoutingPathsPerRule
              }) else {
            throw IPCError.invalidRequest
        }
        if let executionPolicy {
            guard supportsExecutionPolicy else { throw IPCError.unsupported("v1.execution_report") }
            if executionPolicy.usesWorktrees {
                guard supportsTaskWorktrees else { throw IPCError.unsupported("v1.task_workspaces") }
            }
            // Core picks the team here, so pin coverage is checked on the returned assembly.
            let issues = workerSupport.issues(executionPolicy)
            guard issues.isEmpty else { throw IPCError.workerPolicy(issues.joined(separator: " ")) }
            guard executionPolicy.isValid else { throw IPCError.invalidRequest }
        }
        if workerQuestions {
            guard supportsWorkerQuestions else { throw IPCError.unsupported("v1.worker_dialogue") }
        }
        let params = TeamRouteParams(
            thread: thread,
            version: version,
            key: key,
            preset: preset,
            test: test,
            routing: normalizedRules,
            workerQuestions: workerQuestions ? true : nil,
            executionPolicy: executionPolicy?.submitted,
            lead: lead
        )
        let receipt: CoreIPC.DiscoveryReceipt = try await call("v1.team_route", params)
        guard receipt.thread == thread, receipt.version >= 1 else { throw IPCError.invalidResponse }
        return receipt
    }
}

/// Vietnamese wording that keeps configured options, observed history and unknown state distinct.
public enum ProviderRegistryText {
    public static func configuredModel(_ target: CoreIPC.ProviderTarget) -> String {
        target.isDefaultModel ? "mặc định của CLI (không rõ model thật)" : target.model
    }

    public static func authEvidence(_ target: CoreIPC.ProviderTarget) -> String {
        switch target.authEvidence {
        case "response": "Đã quan sát phản hồi trước đó (không bảo đảm trạng thái phiên hiện tại)"
        case "auth_required": "Đã quan sát từ chối đăng nhập (tự xác thực lại trong terminal)"
        default: "Không rõ trạng thái đăng nhập (chưa quan sát)"
        }
    }

    public static func quotaSummary(_ target: CoreIPC.ProviderTarget) -> String {
        guard let quota = target.quota else {
            return "Hạn mức còn lại: không rõ (Omni không dò hạn mức chủ động)"
        }
        if let resetAt = quota.resetAt {
            let date = Date(timeIntervalSince1970: TimeInterval(resetAt))
            return "Đã quan sát hết hạn mức · mốc reset báo cáo: \(date.formatted(date: .omitted, time: .shortened)) · hạn mức còn lại không rõ"
        }
        return "Đã quan sát hết hạn mức trước đó · chưa rõ mốc hồi và hạn mức còn lại"
    }

    public static func blockedReason(_ code: String?) -> String? {
        switch code {
        case nil: nil
        case "missing_cli": "Bỏ qua định tuyến: không tìm thấy tệp thực thi CLI"
        case "auth_required": "Bỏ qua định tuyến: quan sát lỗi đăng nhập trước đó"
        case "quota_until_reset": "Bỏ qua định tuyến: hạn mức chưa tới mốc hồi đã báo cáo"
        case "model_unavailable": "Bỏ qua định tuyến: model này từng bị từ chối"
        case let other?: "Bỏ qua định tuyến (\(other))"
        }
    }
}
