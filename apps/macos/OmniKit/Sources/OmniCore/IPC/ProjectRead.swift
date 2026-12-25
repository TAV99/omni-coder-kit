import Foundation

// K1: Core reads project files for the Lead during a conversation, once the person allows it for the project.
// Wire contract: native/IPC.md, "Project reads in discovery". The CLI itself never gets file access.

extension CoreIPC {
    /// `v1.health.project_read_capabilities`. Its version is independent of the protocol.
    public struct ProjectReadCapabilities: Decodable, Sendable, Equatable {
        public static let supportedVersion = 1
        public let version: Int
    }

    /// Whether the Lead may read this project. Revision 0 means the person has not answered yet.
    public struct ProjectReadSetting: Decodable, Sendable, Equatable {
        /// Which CLIs an answer is for. Before K3b an answer named one CLI at a time.
        public enum Covers: Decodable, Sendable, Equatable {
            case any, providers([String])

            public init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let providers = try? container.decode([String].self) { self = .providers(providers) }
                else { self = try container.decode(String.self) == "any" ? .any : .providers([]) }
            }
        }

        /// The answer for every project without its own.
        public struct AllProjects: Decodable, Sendable, Equatable {
            public let allowed: Bool
            public let revision: Int64
        }

        public let allowed: Bool
        public let revision: Int64
        /// These three are nil from a Core before K3b.
        public let covers: Covers?
        /// Whose answer applies here: this project's own, or the one for all projects.
        public let scope: String?
        public let all: AllProjects?

        public var isAnswered: Bool { revision > 0 || scope == ReadScope.all.rawValue }

        /// Whether to ask before a message goes to this CLI. A "no" is never asked again.
        public func needsAnswer(for provider: Runtime) -> Bool {
            guard isAnswered else { return true }
            guard allowed, case .providers(let known)? = covers else { return false }
            return !known.contains(provider.rawValue)
        }
    }

    public enum ReadScope: String, Codable, Sendable { case project, all }

    /// One read Core recorded on a turn. Never the text or the search results.
    public struct ProjectReadRecord: Decodable, Sendable, Equatable {
        public let path: String?
        public let from, lines: Int?
        /// `list` or `search`. Absent for a file.
        public let operation: String?
        public let search: String?
        /// The files a search went through.
        public let files: [ProjectReadRecord]?
    }
}

extension CoreIPC.DiscoveryEntry {
    /// What the Lead read on this turn, in order. Empty when nothing was read or this build cannot tell.
    public var projectReads: [CoreIPC.ProjectReadRecord] {
        guard let reads, reads != .null, let data = try? JSONEncoder().encode(reads) else { return [] }
        return (try? RPC.decoder().decode([CoreIPC.ProjectReadRecord].self, from: data)) ?? []
    }
}

extension RustCoreClient {
    private struct ReadQuery: Encodable { let project: String }
    private struct ReadChange: Encodable { let project: String; let allow: Bool; let revision: Int64; let key: String; let scope: CoreIPC.ReadScope? }

    public static func supportsProjectRead(_ health: CoreIPC.Health) -> Bool {
        health.supports("v1.project_read")
            && health.projectReadCapabilities?.version == CoreIPC.ProjectReadCapabilities.supportedVersion
    }

    public var supportsProjectRead: Bool { Self.supportsProjectRead(health) }

    public func projectRead(_ project: String) async throws -> CoreIPC.ProjectReadSetting {
        guard supportsProjectRead else { throw IPCError.unsupported("v1.project_read") }
        return try await call("v1.project_read", ReadQuery(project: project))
    }

    /// Only from the person's own click. Core refuses a revision the app did not just read.
    public func setProjectRead(_ project: String, allow: Bool, revision: Int64, key: String,
                               scope: CoreIPC.ReadScope? = nil) async throws -> CoreIPC.ProjectReadSetting {
        guard supportsProjectRead, scope == nil || supportsReadScopes else { throw IPCError.unsupported("v1.project_read") }
        return try await call("v1.project_read", ReadChange(project: project, allow: allow, revision: revision, key: key, scope: scope))
    }
}

public enum ProjectReadText {
    public static let title = "Lead được đọc tệp của dự án"
    public static let allTitle = "Cho đọc ở mọi dự án chưa có lựa chọn riêng"

    /// `lead` names the one CLI an older Core asks about. Nil covers whichever CLI the person picks.
    public static func question(lead: String?) -> String {
        guard let lead else {
            return "Câu trả lời sẽ dựa trên tệp thật của dự án. Nội dung tệp được đọc sẽ gửi tới nhà cung cấp của CLI bạn chọn, kể cả khi về sau bạn đổi sang CLI khác. "
                + "Omni bỏ qua tệp ẩn, tệp Git đã bỏ qua và tệp có dấu hiệu chứa khóa hay mật khẩu, nhưng không bắt được mọi trường hợp. "
                + "Bạn đổi được lựa chọn này trong Cài đặt."
        }
        return "Lead sẽ trả lời dựa trên tệp thật của dự án. Nội dung tệp được đọc sẽ gửi tới nhà cung cấp của \(lead). "
            + "Core bỏ qua tệp ẩn, tệp Git đã bỏ qua và tệp có dấu hiệu chứa khóa hay mật khẩu, nhưng không bắt được mọi trường hợp. "
            + "Bạn đổi được lựa chọn này trong Cài đặt."
    }

    /// "Đã đọc 3 tệp · tìm 1 lần", or nil when nothing was read.
    public static func summary(_ reads: [CoreIPC.ProjectReadRecord]) -> String? {
        let files = Set(reads.filter { $0.operation == nil }.compactMap(\.path)).count
        let searches = reads.filter { $0.operation == "search" }.count
        let lists = reads.filter { $0.operation == "list" }.count
        let parts = [files > 0 ? "đọc \(files) tệp" : nil, searches > 0 ? "tìm \(searches) lần" : nil,
                     lists > 0 ? "xem \(lists) thư mục" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : "Đã " + parts.joined(separator: " · ")
    }

    public static func row(_ read: CoreIPC.ProjectReadRecord) -> String {
        let path = read.path ?? "?"
        switch read.operation {
        case "list": return "Danh sách thư mục \(["", "."].contains(path) ? "gốc của dự án" : path)"
        case "search": return "Tìm “\(read.search ?? "?")” trong \(read.files?.count ?? 0) tệp"
        default:
            guard let from = read.from, let lines = read.lines, lines > 0 else { return path }
            return "\(path) · dòng \(lines == 1 ? "\(from)" : "\(from)–\(from + lines - 1)")"
        }
    }
}
