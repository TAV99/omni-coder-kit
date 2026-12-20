import Foundation

extension CoreIPC {
    public struct MCPInventory: Decodable, Sendable {
        public let servers, found: [MCPServer]
        public let limit: Int
    }

    public struct MCPServer: Decodable, Sendable, Identifiable {
        public let id, pin, name, origin: String
        public let command, url: String?
        public let args, env, headers, roles: [String]
        public let enabled: Bool
        public let tools: [MCPTool]
        public let grants: [Grant]

        public struct Grant: Decodable, Sendable {
            public let role, operation: String
        }

        public let standingEligible: Bool?

        public func permits(_ role: MCPRole, operation: String) -> Bool {
            standingEligible == true && roles.contains(role.rawValue)
                && tools.contains { $0.name == operation && $0.readOnly }
                && grants.contains { $0.role == role.rawValue && $0.operation == operation }
        }
    }

    public struct MCPTool: Decodable, Sendable {
        public let name, description: String
        public let readOnly: Bool
        public let inputSchema: JSONValue
    }

    public enum MCPRole: String, Encodable, CaseIterable, Sendable {
        case lead, worker, reviewer
    }

    /// Every change refers to the exact server version that the user reviewed.
    /// Secret values are write-only. Never include a request in a diagnostic.
    public struct MCPChange: Encodable, Sendable {
        public enum Action: String, Encodable, Sendable {
            case `import`, add, enable, refresh, authorize, secret, role, grant, limit, remove
        }

        let project: String
        public let action: Action
        let id, pin: String?
        let role: MCPRole?
        let operation: String?
        let enabled: Bool?
        let key, value: String?
        let limit: Int?

        public init(project: String, action: Action, server: MCPServer? = nil,
                    role: MCPRole? = nil, operation: String? = nil, enabled: Bool? = nil,
                    key: String? = nil, value: String? = nil, limit: Int? = nil) {
            self.project = project
            self.action = action
            id = server?.id
            pin = server?.pin
            self.role = role
            self.operation = operation
            self.enabled = enabled
            self.key = key
            self.value = value
            self.limit = limit
        }
    }
}

extension RustCoreClient {
    public var supportsMCPGateway: Bool {
        health.supports("v1.mcp_inventory") && health.supports("v1.mcp_configure")
    }

    public func mcpInventory(project: String) async throws -> CoreIPC.MCPInventory {
        struct Query: Encodable { let project: String }
        return try await call("v1.mcp_inventory", Query(project: project))
    }

    public func configureMCP(_ change: CoreIPC.MCPChange) async throws {
        struct Receipt: Decodable { let ok: Bool }
        let receipt: Receipt = try await call("v1.mcp_configure", change)
        guard receipt.ok else { throw IPCError.invalidResponse }
    }
}
