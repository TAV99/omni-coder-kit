import Foundation

// P6: recover an interrupted CLI session into one child run. Separate from worker recovery
// gates inside a run and from resuming a paused run.

extension CoreIPC {
    public struct RecoveryWave: Codable, Sendable, Hashable {
        public let attempt, wave: Int
        public let digest: String
    }

    /// `v1.recovery_status`. Read-only: the gate and checkpoints are history, not permission.
    public struct RecoveryStatus: Codable, Sendable, Equatable {
        public let id: Int64
        public let status: String
        public let phase: String?
        /// available, recovered, not_interrupted, cancellation_requested, no_checkpoint,
        /// inputs_changed or retry_required. Anything else reads as unavailable.
        public let state: String
        public let recoveredId: Int64?
        public let pendingGate: String?
        /// Candidate task IDs or independent worker names. The child reports actual reuse.
        public let checkpointTasks: [String]
        public let waves: [RecoveryWave]?
        public let interactive: Bool?
        public let manualRecovery: Bool?

        public var isAvailable: Bool { state == "available" }
    }
}

/// The one request key for recovering a parent, kept on disk before it is sent so a lost
/// reply is retried with the same parent and key, even after the app restarts.
public struct RecoveryKeys: Sendable {
    let store: String

    public init(home: String) { store = "omni.native.recovery." + home }

    public func key(for parent: Int64) -> String? {
        (UserDefaults.standard.dictionary(forKey: store) as? [String: String])?[String(parent)]
    }

    /// The saved key, or a new one saved before it is returned.
    public func reserve(for parent: Int64) -> String {
        if let saved = key(for: parent) { return saved }
        let key = "recover-\(parent)-" + UUID().uuidString.lowercased()
        var all = UserDefaults.standard.dictionary(forKey: store) as? [String: String] ?? [:]
        all[String(parent)] = key
        UserDefaults.standard.set(all, forKey: store)
        return key
    }

    public func forget(_ parent: Int64) {
        var all = UserDefaults.standard.dictionary(forKey: store) as? [String: String] ?? [:]
        all[String(parent)] = nil
        UserDefaults.standard.set(all, forKey: store)
    }
}

extension RustCoreClient {
    private struct RunID: Encodable { let id: Int64 }
    private struct RecoverParams: Encodable { let id: Int64; let key: String; let wave: CoreIPC.RecoveryWave? }

    public func recoveryStatus(_ id: Int64) async throws -> CoreIPC.RecoveryStatus {
        let status: CoreIPC.RecoveryStatus = try await call("v1.recovery_status", RunID(id: id))
        guard status.id == id, status.checkpointTasks == status.checkpointTasks.sorted(),
              (status.state == "recovered") == (status.recoveredId != nil),
              status.recoveredId.map({ $0 != id }) ?? true
        else { throw IPCError.invalidResponse }
        return status
    }

    /// Creates, or with the same key replays, the single recovery child of `id`.
    public func recover(_ id: Int64, key: String, wave: CoreIPC.RecoveryWave? = nil) async throws -> CoreIPC.Started {
        let child: CoreIPC.Started = try await call("v1.recover", RecoverParams(id: id, key: key, wave: wave))
        guard child.id > 0, child.id != id else { throw IPCError.invalidResponse }
        return child
    }

    /// Where recovery keys for this Core home are kept.
    public var recoveryKeys: RecoveryKeys { RecoveryKeys(home: home.standardizedFileURL.path) }
}
