import Foundation

/// A negotiated Core v1 connection. Reconnect explicitly after a transport failure.
/// Each invocation uses a new socket and never resubmits a mutation on its own.
public struct RustCoreClient: Sendable {
    public let health: CoreIPC.Health
    let home: URL

    private struct Empty: Encodable {}
    private struct Events: Encodable { let id, after, through: Int64 }
    private struct Preset: Encodable { let name: String; let team: [CoreIPC.Agent] }
    private struct Saved: Decodable { let saved: String }

    public static func connect(home explicit: URL? = nil) async throws -> Self {
        let env = ProcessInfo.processInfo.environment
        let home: URL
        if let explicit {
            home = explicit
        } else if let override = env["OMNI_NATIVE_HOME"] {
            guard override.hasPrefix("/") else { throw IPCError.unsafeHome }
            home = URL(filePath: override)
        } else {
            guard let root = env["HOME"], root.hasPrefix("/") else { throw IPCError.unsafeHome }
            home = URL(filePath: root).appendingPathComponent(".omni-native")
        }
        let health: CoreIPC.Health = try await RPC.call(home: home, method: "v1.health", params: Empty())
        guard health.protocol == 1 else { throw IPCError.incompatibleProtocol(health.protocol) }
        return Self(health: health, home: home)
    }

    func call<P: Encodable & Sendable, R: Decodable & Sendable>(_ method: String, _ params: P) async throws -> R {
        guard health.supports(method) else { throw IPCError.unsupported(method) }
        return try await RPC.call(home: home, method: method, params: params)
    }

    /// One `v1.probe` row. A row this build cannot read becomes nil instead of failing the check.
    struct ProbeRow: Decodable, Sendable {
        let provider: CoreIPC.Provider?
        init(from decoder: Decoder) throws { provider = try? CoreIPC.Provider(from: decoder) }
    }

    /// Explicit version check only. A row for a CLI this build does not know is skipped, not fatal.
    public func probe() async throws -> [CoreIPC.Provider] {
        let rows: [ProbeRow] = try await call("v1.probe", Empty())
        return rows.compactMap(\.provider)
    }

    /// What this connection accepts for new worker policies. Replaced with the connection.
    public var workerSupport: WorkerSupport { WorkerSupport(health: health) }
    public func teams() async throws -> [String] { try await call("v1.teams", Empty()) }

    public func team(_ name: String) async throws -> [CoreIPC.Agent] {
        try await call("v1.team", ["name": name])
    }

    public func saveTeam(_ name: String, team: [CoreIPC.Agent]) async throws {
        try CoreIPC.requireCLI(team)
        let response: Saved = try await call("v1.save_team", Preset(name: name, team: team))
        guard response.saved == name else { throw IPCError.invalidResponse }
    }

    public func start(_ job: CoreIPC.Job) async throws -> CoreIPC.Started {
        try await call("v1.start", job)
    }

    public func history(before: Int64? = nil) async throws -> [CoreIPC.Summary] {
        try await history(project: nil, before: before)
    }

    public func run(_ id: Int64) async throws -> CoreIPC.Run {
        let run: CoreIPC.Run = try await call("v1.run", ["id": id])
        guard run.id == id else { throw IPCError.invalidResponse }
        return run
    }

    public func graph(_ id: Int64) async throws -> CoreIPC.Graph {
        let graph: CoreIPC.Graph = try await call("v1.graph", ["id": id])
        guard graph.id == id else { throw IPCError.invalidResponse }
        return graph
    }

    public func handoff(_ id: Int64) async throws -> String {
        try await call("v1.handoff", ["id": id])
    }

    public enum Control: String, Sendable { case pause, resume, cancel }

    public func control(_ command: Control, runID: Int64) async throws -> CoreIPC.ControlResult {
        let result: CoreIPC.ControlResult = try await call("v1." + command.rawValue, ["id": runID])
        guard result.id == runID else { throw IPCError.invalidResponse }
        return result
    }

    public func snapshot(_ id: Int64) async throws -> CoreIPC.Snapshot {
        let snapshot: CoreIPC.Snapshot = try await call("v1.snapshot", ["id": id])
        guard snapshot.run.id == id, snapshot.throughSeq >= 0,
              (snapshot.run.coordinated == true) == (snapshot.graph != nil),
              snapshot.graph.map({ $0.id == id && $0.status == snapshot.run.status }) ?? true
        else { throw IPCError.invalidResponse }
        return snapshot
    }

    /// Drain only events visible at this snapshot. Persist throughSeq after applying
    /// the entire batch. Interrupted reads leave the caller's cursor unchanged.
    public func events(after saved: CoreIPC.Cursor, through snapshot: CoreIPC.Snapshot) async throws -> [CoreIPC.Event] {
        let id = snapshot.run.id
        let through = snapshot.throughSeq
        guard saved.runID == id, saved.after >= 0, saved.after <= through else { throw IPCError.invalidCursor }
        var cursor = saved
        var events: [CoreIPC.Event] = []
        while cursor.after < through {
            let request = Events(id: id, after: cursor.after, through: through)
            let page: [CoreIPC.Event] = try await call("v1.events", request)
            let fresh = try cursor.consume(page, runID: id, through: through)
            guard !fresh.isEmpty else { throw IPCError.invalidCursor }
            events += fresh
        }
        return events
    }
}
