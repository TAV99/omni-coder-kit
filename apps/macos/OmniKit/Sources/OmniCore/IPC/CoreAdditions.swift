import CryptoKit
import Foundation

/// Wire types for the P1 and P2 sections of native/IPC.md. All fields are additive:
/// absent optional fields mean "unknown", never "false" or "none".
extension CoreIPC {
    // MARK: P1 · history

    /// One project from `v1.projects`. Status and started describe its latest run.
    public struct ProjectRow: Decodable, Sendable, Equatable, Identifiable {
        public let project: String
        public let lastId: Int64
        public let runCount: Int
        public let activeId: Int64?
        public let status: String
        public let started: Date
        public var id: String { project }
    }

    public struct Edge: Codable, Sendable, Equatable {
        public let from, to: String
    }

    public struct Wave: Codable, Sendable, Equatable {
        public let wave: Int
        public let tasks: [String]
    }

    // MARK: P1 · timeline

    /// A filtered page of run activity. Pin `through` to `throughSeq` for later pages.
    public struct Timeline: Decodable, Sendable {
        public let id: Int64
        public let parent: Int64?
        public let throughSeq, nextAfter: Int64
        public let hasMore: Bool
        public let items: [TimelineItem]
    }

    /// Selected fields only. Raw prompts, chat, proposals and diagnostics never appear here.
    public struct TimelineItem: Decodable, Sendable, Equatable {
        public let seq: Int64
        public let at: Date
        public let phase, agent, kind: String
        public let planVersion: Int?
        public let attempt, revision: Int?
        public let data: JSONValue
    }

    // MARK: P1 · Lead and reviewer routes

    /// The CLI that currently serves the Lead or reviewer. The original team stays in run.team.
    public struct RoleRoute: Codable, Sendable, Equatable {
        public let name, connection: String
        public let provider: Runtime
        public let model: String
        public let switches, remaining: Int
        public let lastOutcome: String?
    }

    public struct Roles: Codable, Sendable, Equatable {
        public let lead, reviewer: RoleRoute?
    }

    /// One CLI in `v1.providers`. Auth and quota are observations, never a balance or a login check.
    public struct ProviderReport: Decodable, Sendable, Equatable {
        public let available: Bool
        public let version: String?
        public let observations: Int?
        public let lastOutcome, lastModel: String?
        public let requestedModels: [String]?
        public let auth, quota: String?
    }

    // MARK: P2 · project inventory

    public struct Extensions: Decodable, Sendable, Equatable {
        public let project: String
        public let sources: [String: String]
        public let skills: [String: SkillStatus]
        public let agents: [String: AgentInventory]
        public let policy: Policy
        public let mcp: [String: MCPEntry]
        public let plugins: [String: PluginEntry]

        public struct SkillStatus: Decodable, Sendable, Equatable {
            public let status: String
            public let bytes: Int?
            public let sha256: String?
        }

        public struct AgentInventory: Decodable, Sendable, Equatable {
            public let role: Role
            public let provider: Runtime
            public let model: String?
            public let skills: [String]
            public let fallbackWorkers: [String]?
            public let fallbackClis: [FallbackCLI]?
            /// Current digests of the readable selected skills: what a pin would record now.
            /// The pins actually saved live on the preset's agent.
            public let skillPins: [String: String]?
            public let bytes: Int
            public let ready: Bool
            public let issues: [String]
        }

        public struct Policy: Decodable, Sendable, Equatable {
            public let maxSkills, skillBytes: Int
        }

        public struct MCPEntry: Decodable, Sendable, Equatable { public let access: String }
        public struct PluginEntry: Decodable, Sendable, Equatable { public let configured, enabled: Bool }
    }

    // MARK: P2 · Ship

    /// The export state of a run's reviewed candidate. Only `ready` can export.
    public struct Ship: Codable, Sendable, Equatable {
        public let id: Int64
        public let status, state: String
        public let canExport: Bool
        public let test: String?
        public let fileCount: Int?
        /// Identifies the workspace evidence. Never use it for a decision.
        public let testedDigest: String?
        /// Binds run, job, evidence and output. Decisions and export use this one.
        public let digest: String?
    }

    /// A point-in-time look at the project's Git checkout. Read-only: no RPC creates a branch.
    public struct GitStatus: Codable, Sendable, Equatable {
        public let id: Int64
        public let status, state: String
        /// Only "ready" sets this. It means the terminal command may be shown, not that it is allowed.
        public let canCommit: Bool
        public let test: String?
        public let fileCount: Int?
        public let testedDigest: String?
        public let digest: String?
        /// The checkout's current HEAD.
        public let head: String?
        /// The proposed or recorded local branch.
        public let branch: String?
        /// The parent HEAD recorded when the branch was created.
        public let baseHead: String?
        public let commit: String?
        /// True when Core established the commit from a matching ref after a missing receipt.
        public let recovered: Bool?

        /// The command a person may run in a local terminal. Shown, never executed by the app.
        public var command: String? {
            guard canCommit, state == "ready", let digest else { return nil }
            return "omni-core git-commit \(id) \(digest)"
        }
    }

    /// Local copy for a draft pull request and release notes. Nothing is posted anywhere.
    public struct ShipDraft: Codable, Sendable, Equatable {
        public struct PullRequest: Codable, Sendable, Equatable {
            public let title, body: String
            public let draft: Bool
        }
        public let id: Int64
        public let digest, testedDigest, suggestedBranch: String
        public let pullRequest: PullRequest
        public let releaseNotes: String
        public let published: Bool
    }

    /// Local receipts of terminal GitHub sends (P4). Core reads SQLite only; nothing here contacts GitHub.
    public struct GitHubStatus: Codable, Sendable, Equatable {
        public let id: Int64
        /// Nil means no attempt was recorded for that kind.
        public let pr: GitHubReceipt?
        public let release: GitHubReceipt?

        /// Every slot must belong to this run and sit under its own kind.
        public func belongs(to run: Int64) -> Bool {
            id == run && [("pr", pr), ("release", release)].allSatisfy { kind, slot in
                slot.map { $0.id == run && $0.kind == kind && ($0.state == "pending") == ($0.url == nil) } ?? true
            }
        }
    }

    public struct GitHubReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let kind, digest, repo, repoId, visibility: String
        /// A PR base branch or a release tag.
        public let reference: String
        public let branch, baseHead, commit: String
        public let titleSha256, bodySha256: String
        /// "pending": the outcome is uncertain. "verified": a matching draft was observed at `at`.
        public let state: String
        public let url: String?
        public let at: Date

        public var isPR: Bool { kind == "pr" }

        /// The read-only check a person may run to settle a pending attempt. Shown, never executed.
        public var checkCommand: String? {
            guard state == "pending" else { return nil }
            return "omni-core github-check \(id) \(digest) \(repo) \(kind) \(reference)"
        }
    }

    /// Cached results of terminal `github-refresh` reads (P5). Core reads its journal only.
    public struct GitHubTracking: Codable, Sendable, Equatable {
        public let id: Int64
        /// Nil means no refresh was recorded for that target.
        public let pr: TrackingSlot?
        public let release: TrackingSlot?

        public func belongs(to run: Int64) -> Bool {
            id == run && [("pr", pr), ("release", release)].allSatisfy { kind, slot in
                guard let slot else { return true }
                let success = slot.lastSuccess.map { $0.kind == kind && $0.seq <= slot.seq } ?? true
                return success && ["ok", "failed"].contains(slot.outcome) && (slot.outcome == "failed" || slot.lastSuccess?.seq == slot.seq)
            }
        }
    }

    public struct TrackingSlot: Codable, Sendable, Equatable {
        /// The most recent attempt, successful or not.
        public let seq: Int64
        public let at: Date
        /// "ok" or "failed".
        public let outcome: String
        public let reason: String?
        /// The newest successful observation. Historical when `outcome` is "failed".
        public let lastSuccess: TrackingObservation?

        public var failed: Bool { outcome == "failed" }
    }

    public struct TrackingObservation: Codable, Sendable, Equatable {
        public let seq: Int64
        public let at: Date
        public let kind, state: String
        /// The original reviewed commit, not a merge commit.
        public let commit: String
        public let url: String
        // Pull request fields.
        public let number: Int?
        public let review, mergeState: String?
        /// The observed target tip.
        public let baseHead: String?
        public let baseChanged: Bool?
        public let mergeCommit: String?
        public let ci: CISummary?
        // Release fields.
        public let releaseId: Int64?
        public let prerelease: Bool?
    }

    /// Counts over the checks GitHub returned. Only "passed" means every returned check succeeded.
    public struct CISummary: Codable, Sendable, Equatable {
        public let state: String
        public let total, passed, failed, pending, skipped, unknown: Int
    }

    public struct ExportedPatch: Decodable, Sendable {
        public let id: Int64
        public let digest, patch, patchSha256: String

        /// SHA-256 over the exact UTF-8 bytes, without any newline normalization.
        public var verified: Bool {
            SHA256.hash(data: Data(patch.utf8)).map { String(format: "%02x", $0) }.joined() == patchSha256
        }
    }
}

/// Generic JSON for timeline data. Object keys are kept exactly as Core sent them.
public enum JSONValue: Codable, Sendable, Equatable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { object[key] } else { nil }
    }

    public var string: String? { if case .string(let value) = self { value } else { nil } }
    public var int: Int? { if case .number(let value) = self { Int(exactly: value) } else { nil } }
    public var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    public var array: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    public var strings: [String] { array?.compactMap(\.string) ?? [] }
    public var count: Int? {
        switch self {
        case .array(let value): value.count
        case .object(let value): value.count
        default: nil
        }
    }
}

extension RustCoreClient {
    private struct HistoryPage: Encodable { let before: Int64?; let project: String?; let limit: Int? }
    private struct ProjectPage: Encodable { let before: Int64?; let limit: Int? }
    private struct TimelinePage: Encodable { let id, after: Int64; let through: Int64?; let limit: Int? }
    private struct ProviderQuery: Encodable { let id: Int64? }
    private struct Inventory: Encodable { let project: String; let team: [CoreIPC.Agent]? }
    private struct Selection: Encodable { let id: Int64; let digest: String }

    /// Projects newest first. Pass the last row's lastId as the exclusive `before`.
    public func projects(before: Int64? = nil, limit: Int? = nil) async throws -> [CoreIPC.ProjectRow] {
        try await call("v1.projects", ProjectPage(before: before, limit: limit))
    }

    /// Runs newest first, for one exact canonical project or all projects.
    public func history(project: String?, before: Int64? = nil, limit: Int? = nil) async throws -> [CoreIPC.Summary] {
        let rows: [CoreIPC.Summary] = try await call("v1.history", HistoryPage(before: before, project: project, limit: limit))
        guard project.map({ project in rows.allSatisfy { $0.project == project } }) ?? true else { throw IPCError.invalidResponse }
        return rows
    }

    public func timeline(_ id: Int64, after: Int64, through: Int64? = nil, limit: Int? = nil) async throws -> CoreIPC.Timeline {
        let page: CoreIPC.Timeline = try await call("v1.timeline", TimelinePage(id: id, after: after, through: through, limit: limit))
        guard page.id == id, page.nextAfter >= after, page.nextAfter <= page.throughSeq,
              through.map({ page.throughSeq <= $0 }) ?? true,
              zip(page.items, page.items.dropFirst()).allSatisfy({ $0.seq < $1.seq }),
              page.items.allSatisfy({ $0.seq > after && $0.seq <= page.throughSeq })
        else { throw IPCError.invalidCursor }
        return page
    }

    /// CLI versions plus what the given run observed. Omit the run for discovery only.
    public func providers(run id: Int64? = nil) async throws -> [Runtime: CoreIPC.ProviderReport] {
        let raw: [String: CoreIPC.ProviderReport] = try await call("v1.providers", ProviderQuery(id: id))
        return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in Runtime(rawValue: key).map { ($0, value) } })
    }

    /// Read-only inventory. Never enables a skill, launches a server or changes a team.
    public func extensions(project: String, team: [CoreIPC.Agent]?) async throws -> CoreIPC.Extensions {
        if let team { try CoreIPC.requireCLI(team) }
        let result: CoreIPC.Extensions = try await call("v1.extensions", Inventory(project: project, team: team))
        guard result.project == project else { throw IPCError.invalidResponse }
        return result
    }

    public func ship(_ id: Int64) async throws -> CoreIPC.Ship {
        let ship: CoreIPC.Ship = try await call("v1.ship", ["id": id])
        guard ship.id == id else { throw IPCError.invalidResponse }
        return ship
    }

    /// Core runs local Git after releasing its lock, so the answer can be stale at once.
    public func gitStatus(_ id: Int64) async throws -> CoreIPC.GitStatus {
        let status: CoreIPC.GitStatus = try await call("v1.git_status", ["id": id])
        guard status.id == id, !status.canCommit || status.state == "ready" else { throw IPCError.invalidResponse }
        return status
    }

    /// Requires the selected, current candidate digest. Rejects anything claiming publication.
    public func shipDraft(_ id: Int64, digest: String) async throws -> CoreIPC.ShipDraft {
        let draft: CoreIPC.ShipDraft = try await call("v1.ship_draft", Selection(id: id, digest: digest))
        guard draft.id == id, draft.digest == digest, !draft.published, draft.pullRequest.draft else {
            throw IPCError.invalidResponse
        }
        return draft
    }

    /// Local receipts only. A reply for another run, or a slot under the wrong kind, is refused.
    public func githubStatus(_ id: Int64) async throws -> CoreIPC.GitHubStatus {
        let status: CoreIPC.GitHubStatus = try await call("v1.github_status", ["id": id])
        guard status.belongs(to: id) else { throw IPCError.invalidResponse }
        return status
    }

    /// The cached tracking slots for one run. Never contacts GitHub.
    public func githubTracking(_ id: Int64) async throws -> CoreIPC.GitHubTracking {
        let tracking: CoreIPC.GitHubTracking = try await call("v1.github_tracking", ["id": id])
        guard tracking.belongs(to: id) else { throw IPCError.invalidResponse }
        return tracking
    }

    /// Revalidates the selection, then checks the hash over the returned bytes.
    public func exportPatch(_ id: Int64, digest: String) async throws -> CoreIPC.ExportedPatch {
        let exported: CoreIPC.ExportedPatch = try await call("v1.export_patch", Selection(id: id, digest: digest))
        guard exported.id == id, exported.digest == digest, exported.verified else { throw IPCError.invalidResponse }
        return exported
    }
}
