import Foundation

/// P11: run-scoped waiting for a structured quota reset. Only Core dispatches the one retry.
extension CoreIPC {
    /// The latest quota report from one CLI in this run. A nil reset means no reliable deadline.
    public struct QuotaObservation: Codable, Sendable, Equatable {
        public let provider: String
        public let role: String?
        public let taskId: String?
        public let observedAt: Int64?
        public let resetAt: Int64?
    }

    /// One wait. waiting, claimed, resumed, failed, aborted or interrupted.
    public struct QuotaWait: Codable, Sendable, Equatable, Identifiable {
        public let waitId: String
        public let taskId: String?
        public let role: String?
        public let provider: String
        public let state: String
        public let observedAt: Int64?
        public let resetAt: Int64?
        public let remainingRetries: Int?

        public var id: String { waitId }
        public var isOpen: Bool { state == "waiting" || state == "claimed" }
    }

    /// One `v1.quota` read. `active` is the execution state; `maxWaitSeconds` the configured policy.
    public struct QuotaView: Codable, Sendable, Equatable {
        public let id: Int64
        public let status: String
        public let maxWaitSeconds: Int
        public let active: Bool
        public let observations: [QuotaObservation]
        public let waits: [QuotaWait]
    }

    public struct QuotaPolicyReceipt: Decodable, Sendable, Equatable {
        public let id: Int64
        public let accepted: Bool
        public let replayed: Bool
        public let maxWaitSeconds: Int
    }

    public static let maxQuotaWait = 86_400
}

/// A policy change whose receipt is unknown, saved per Core home before sending.
public struct PendingQuotaPolicy: Codable, Sendable, Equatable {
    public let runID: Int64
    public let key: String
    public let maxWaitSeconds: Int
    public var problem: String?
}

/// One saved key and value per run, so an uncertain send is retried with exactly the same input.
public struct QuotaPolicyKeys: Sendable {
    let store: String

    public init(home: String) { store = "omni.native.quota-policy." + home }

    public func pending(for run: Int64) -> PendingQuotaPolicy? {
        guard let data = (UserDefaults.standard.dictionary(forKey: store) as? [String: Data])?[String(run)] else { return nil }
        return try? JSONDecoder().decode(PendingQuotaPolicy.self, from: data)
    }

    /// The saved key when the value matches; otherwise a new key for the new value, saved first.
    public func reserve(run: Int64, maxWaitSeconds: Int) -> PendingQuotaPolicy {
        if let saved = pending(for: run), saved.maxWaitSeconds == maxWaitSeconds { return saved }
        let pending = PendingQuotaPolicy(runID: run, key: "quota-\(run)-" + UUID().uuidString.lowercased(),
                                         maxWaitSeconds: maxWaitSeconds)
        var all = UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:]
        all[String(run)] = try? JSONEncoder().encode(pending)
        UserDefaults.standard.set(all, forKey: store)
        return pending
    }

    public func forget(_ run: Int64) {
        var all = UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:]
        all[String(run)] = nil
        UserDefaults.standard.set(all, forKey: store)
    }
}

extension RustCoreClient {
    private struct QuotaQuery: Encodable { let id: Int64 }
    private struct PolicyParams: Encodable { let id: Int64; let key: String; let maxWaitSeconds: Int }

    public func quota(_ id: Int64) async throws -> CoreIPC.QuotaView {
        let view: CoreIPC.QuotaView = try await call("v1.quota", QuotaQuery(id: id))
        guard view.id == id, (0...CoreIPC.maxQuotaWait).contains(view.maxWaitSeconds),
              view.waits.allSatisfy({ ($0.remainingRetries ?? 0) >= 0 }) else { throw IPCError.invalidResponse }
        return view
    }

    /// A replayed receipt only reports the original change: it never reapplies an older policy.
    public func setQuotaPolicy(_ id: Int64, key: String, maxWaitSeconds: Int) async throws -> CoreIPC.QuotaPolicyReceipt {
        guard (0...CoreIPC.maxQuotaWait).contains(maxWaitSeconds) else { throw IPCError.invalidRequest }
        let r: CoreIPC.QuotaPolicyReceipt = try await call("v1.set_quota_policy",
                                                           PolicyParams(id: id, key: key, maxWaitSeconds: maxWaitSeconds))
        guard r.id == id, r.accepted, r.maxWaitSeconds == maxWaitSeconds else { throw IPCError.invalidResponse }
        return r
    }

    public var quotaPolicyKeys: QuotaPolicyKeys { QuotaPolicyKeys(home: home.standardizedFileURL.path) }
}

/// Plain words for quota facts. Times are absolute; countdowns are computed locally for display only.
public enum QuotaText {
    public static func subject(role: String?, task: String?) -> String {
        if let task { return "tác vụ \(task)" }
        switch role {
        case "lead": return "Lead"
        case "reviewer": return "reviewer"
        case "worker": return "worker"
        default: return role ?? "?"
        }
    }

    public static func state(_ state: String) -> String {
        switch state {
        case "waiting": "đang chờ hồi hạn mức"
        case "claimed": "Core đang thử lại một lần"
        case "resumed": "đã chạy lại thành công"
        case "failed": "thử lại vẫn lỗi, quay về khôi phục thường"
        case "aborted": "đã dừng chờ"
        case "interrupted": "bị ngắt khi Core dừng, không hẹn giờ lại"
        default: state
        }
    }

    public static func limit(_ seconds: Int) -> String {
        if seconds == 0 { return "tắt" }
        if seconds % 3600 == 0 { return "tối đa \(seconds / 3600) giờ" }
        if seconds >= 3600 { return "tối đa \(seconds / 3600) giờ \(seconds % 3600 / 60) phút" }
        return "tối đa \(max(1, seconds / 60)) phút"
    }

    /// "còn 1:02:03" before the reset, or nil once it has passed.
    public static func countdown(to reset: Int64, now: Date) -> String? {
        let left = Int(reset) - Int(now.timeIntervalSince1970.rounded(.down))
        guard left > 0 else { return nil }
        let (h, m, s) = (left / 3600, left % 3600 / 60, left % 60)
        return h > 0 ? String(format: "còn %d:%02d:%02d", h, m, s) : String(format: "còn %d:%02d", m, s)
    }
}
