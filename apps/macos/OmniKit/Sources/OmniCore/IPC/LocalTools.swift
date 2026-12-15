import Foundation

// P12: the interactive Lead may ask for up to three read-only lookups during planning.
// Each one needs its own decision. Swift never runs a tool, edits the registry or calls a provider.

extension CoreIPC {
    /// The most lookups Core accepts in one run, denials and revisions included.
    public static let maxToolRequests = 3

    /// One registry entry. Blocked entries carry only adapter, operation and state.
    public struct ToolAdapter: Codable, Sendable, Equatable, Identifiable {
        public let adapter, operation, state: String
        /// True only for an exact match in the active Lead's frozen catalog. A gate and decision are still required.
        public let eligible: Bool?
        public let transport, access, sha256, adapterDigest: String?
        /// Required argument names. Values come from the Lead and appear only in the private preview.
        public let arguments: [String]?

        public var id: String { adapter }
    }

    /// Passive project declarations from P2. Core never runs them.
    public struct ToolDiscovery: Codable, Sendable, Equatable {
        public let mcp: [String: JSONValue]?
        public let plugins: [String: JSONValue]?
        public let sources: [String: String]?

        public var mcpNames: [String] { (mcp ?? [:]).keys.sorted() }
        public var pluginNames: [String] { (plugins ?? [:]).keys.sorted() }
    }

    /// A request as the public summary shows it: no argument values, paths or output.
    public struct ToolSummary: Codable, Sendable, Equatable, Identifiable {
        public let requestId: String
        public let version: Int
        public let adapter, operation: String
        public let transport: String?
        /// pending, allowed, running, succeeded, denied, expired, failed, cancelled or unknown.
        public let state: String
        public let decision: String?
        public let resultDigest: String?

        public var id: String { requestId }
        public var isOpen: Bool { ["pending", "allowed", "running"].contains(state) }
    }

    /// One `v1.tools` read for a run.
    public struct ToolsView: Codable, Sendable, Equatable {
        public let id: Int64
        public let status: String
        /// The submitted `local_tools` flag.
        public let enabled: Bool
        /// absent, blocked or ok: the owner registry in the Core home, never a project file.
        public let registry: String
        public let discovered: ToolDiscovery?
        public let adapters: [ToolAdapter]
        public let requests: [ToolSummary]
    }

    /// The private preview of one request. It never includes file contents or an executable path.
    public struct ToolRequest: Codable, Sendable, Equatable {
        public let id: Int64
        public let requestId: String
        public let version: Int
        public let state: String
        public let role: String
        public let adapter, operation, transport, access: String
        public let arguments: [String: String]
        /// Project-relative paths whose frozen contents the adapter receives.
        public let inputs: [String]
        public let timeoutMs: Int
        public let sha256, projectDigest, adapterDigest, argumentDigest, inputDigest, requestDigest: String
    }

    public struct ToolReceipt: Codable, Sendable, Equatable {
        public let id: Int64
        public let requestId: String
        public let version: Int
        public let decision: String
        public let accepted, replayed: Bool
    }

    /// One lookup a plan relied on, bound by digests.
    public struct ToolResultRef: Codable, Sendable, Equatable, Identifiable {
        public let requestId, adapter, requestDigest, resultDigest: String

        public var id: String { requestId }
    }

    public enum ToolDecision: String, Codable, Sendable {
        case allowOnce = "allow_once"
        case deny
    }
}

extension CoreIPC.Gate {
    /// P12: Core waits for one decision on a Lead lookup.
    public var isTool: Bool { kind == "tool" }
}

/// A decision whose receipt is unknown. Resent only by the person, with the same key and choice.
public struct PendingToolDecision: Codable, Sendable, Equatable {
    public let runID: Int64
    public let requestId: String
    public let version: Int
    public let decision: CoreIPC.ToolDecision
    public let key: String
    public var problem: String?

    public init(runID: Int64, requestId: String, version: Int, decision: CoreIPC.ToolDecision, key: String) {
        self.runID = runID
        self.requestId = requestId
        self.version = version
        self.decision = decision
        self.key = key
    }
}

extension RustCoreClient {
    private struct ToolsQuery: Encodable { let id: Int64 }
    private struct RequestQuery: Encodable { let id: Int64; let requestId: String }
    private struct DecideParams: Encodable {
        let id: Int64
        let requestId: String
        let version: Int
        let key: String
        let decision: CoreIPC.ToolDecision
    }

    private static func isDigest(_ value: String?) -> Bool {
        value.map { $0.utf8.count == 64 && $0.allSatisfy { $0.isHexDigit && !$0.isUppercase } } ?? true
    }

    /// All three P12 methods. Without them the app never asks Core for local tools.
    public var supportsLocalTools: Bool { Self.supportsLocalTools(health) }

    public static func supportsLocalTools(_ health: CoreIPC.Health) -> Bool {
        ["v1.tools", "v1.tool_request", "v1.decide_tool"].allSatisfy(health.supports)
    }

    public func tools(_ id: Int64) async throws -> CoreIPC.ToolsView {
        let view: CoreIPC.ToolsView = try await call("v1.tools", ToolsQuery(id: id))
        let ids = view.requests.map(\.requestId)
        guard view.id == id, ["absent", "blocked", "ok"].contains(view.registry),
              Set(ids).count == ids.count, view.requests.count <= CoreIPC.maxToolRequests,
              view.requests.allSatisfy({ Self.isDigest($0.resultDigest) }),
              view.adapters.allSatisfy({ Self.isDigest($0.sha256) && Self.isDigest($0.adapterDigest) })
        else { throw IPCError.invalidResponse }
        return view
    }

    public func toolRequest(_ id: Int64, requestId: String) async throws -> CoreIPC.ToolRequest {
        let request: CoreIPC.ToolRequest = try await call("v1.tool_request", RequestQuery(id: id, requestId: requestId))
        let digests = [request.sha256, request.projectDigest, request.adapterDigest,
                       request.argumentDigest, request.inputDigest, request.requestDigest]
        guard request.id == id, request.requestId == requestId, request.role == "lead",
              request.access == "read_only", digests.allSatisfy({ Self.isDigest($0) })
        else { throw IPCError.invalidResponse }
        return request
    }

    /// Exactly the five fields Core accepts. A replayed receipt means this decision was already recorded.
    public func decideTool(_ id: Int64, requestId: String, version: Int, key: String,
                           decision: CoreIPC.ToolDecision) async throws -> CoreIPC.ToolReceipt {
        let receipt: CoreIPC.ToolReceipt = try await call("v1.decide_tool", DecideParams(
            id: id, requestId: requestId, version: version, key: key, decision: decision))
        guard receipt.id == id, receipt.requestId == requestId, receipt.version == version,
              receipt.decision == decision.rawValue, receipt.accepted
        else { throw IPCError.invalidResponse }
        return receipt
    }
}

/// Vietnamese wording shared by the gate, receipts and timeline.
public enum ToolText {
    public static func name(_ adapter: String, _ operation: String) -> String { "\(adapter) · \(operation)" }

    public static func state(_ state: String) -> String {
        switch state {
        case "pending": "đang chờ bạn quyết định"
        case "allowed": "đã cho phép một lần, chờ Core chạy"
        case "running": "Core đang chạy"
        case "succeeded": "có kết quả hợp lệ"
        case "denied": "bạn đã từ chối, không chạy"
        case "expired": "đã hết hạn, không chạy"
        case "failed": "lỗi, không có kết quả dùng được"
        case "cancelled": "đã huỷ, không có kết quả"
        case "unknown": "không rõ kết quả: Core dừng giữa chừng và không chạy lại"
        default: state
        }
    }

    public static func transport(_ transport: String?) -> String {
        switch transport {
        case "mcp_stdio": "MCP qua stdio"
        case "plugin_json": "plugin JSON"
        default: transport ?? "không rõ"
        }
    }

    public static func registry(_ registry: String) -> String {
        switch registry {
        case "absent": "Chưa có tools.json trong thư mục Core. Lead không có công cụ nào để xin."
        case "blocked": "tools.json không đạt kiểm tra quyền hoặc định dạng. Core không dùng công cụ nào."
        default: "Core đọc được tools.json của bạn."
        }
    }

    public static func adapter(_ state: String) -> String {
        switch state {
        case "trusted": "đã xác minh"
        case "unavailable": "máy này thiếu sandbox nên không chạy được"
        case "blocked": "bị chặn: tệp chạy, mã băm hoặc tệp đầu vào không khớp"
        default: state
        }
    }

    /// A short digest for compact receipts. The full value stays selectable in the preview.
    public static func short(_ digest: String) -> String { String(digest.prefix(12)) }
}
