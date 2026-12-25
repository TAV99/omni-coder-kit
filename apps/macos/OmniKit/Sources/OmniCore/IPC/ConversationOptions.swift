import Foundation

// K3b: chat or team, any CLI and the note, in one conversation.
// Wire contract: native/IPC.md, "Conversation options". A Core that does not name a part is never sent its fields.

extension CoreIPC {
    /// `v1.health.conversation_capabilities`. It lists only what Core has built.
    public struct ConversationCapabilities: Decodable, Sendable, Equatable {
        public static let supportedVersion = 1
        public let version: Int
        public let direct, changeLead, note, previewFrom: Bool?
        public let teamLead, readScopes: [String]?
        public let replyBytes: Int?
    }

    /// Whose CLI leads one hand-over. The saved team never changes.
    public enum TeamLead: String, Codable, Sendable { case conversation, preset }

    /// The optional parts of one request, saved with it so a retry sends exactly the same.
    public struct TurnOptions: Codable, Sendable, Equatable {
        /// Answer plainly, without steering towards a design.
        public var direct: Bool?
        /// The CLI for this turn. The conversation takes it over once the turn succeeds.
        public var lead: LeadRequirement?
        /// What the person wrote for the team.
        public var text: String?
        public var teamLead: TeamLead?

        public init(direct: Bool? = nil, lead: LeadRequirement? = nil, text: String? = nil, teamLead: TeamLead? = nil) {
            self.direct = direct
            self.lead = lead
            self.text = text
            self.teamLead = teamLead
        }

        /// Nil when there is nothing to add to the request.
        public var ifAny: Self? { self == Self() ? nil : self }
    }

    /// The CLI's short record of a long conversation. The person can change it.
    public struct ThreadNote: Codable, Sendable, Equatable {
        public static let maxBytes = 4096
        public let text: String
        /// The last version it covers.
        public let through: Int64?
        public let edited: Bool?
    }

    /// What the next message will send along.
    public struct NextContext: Codable, Sendable, Equatable {
        public let note: ThreadNote?
        /// The oldest exchange sent, whole or shortened.
        public let from: Int64?
        /// An older exchange is neither sent nor in the note.
        public let dropped: Bool
    }
}

extension CoreIPC.DiscoveryEntry {
    /// Who wrote this step. Nil from a Core with one CLI per conversation.
    public var writer: CoreIPC.LeadRequirement? {
        guard let provider = lead?["provider"]?.string.flatMap(Runtime.init(rawValue:)) else { return nil }
        return .init(provider: provider, model: lead?["model"]?.string ?? "", effort: lead?["effort"]?.string ?? "")
    }

    /// The CLI stopped in the middle; the text up to there was kept.
    public var isPartial: Bool { output?["partial"] == .bool(true) }
    /// The reply was longer than Core keeps.
    public var isCut: Bool { output?["cut"] == .bool(true) }
    /// Blocks Core hid because they looked like they held a credential, or repeated one.
    public var maskedBlocks: Int { output?["masked"]?.int ?? 0 }
}

extension CoreIPC.DiscoverySnapshot {
    public var nextContext: CoreIPC.NextContext? {
        guard let context, context != .null, let data = try? JSONEncoder().encode(context) else { return nil }
        return try? RPC.decoder().decode(CoreIPC.NextContext.self, from: data)
    }
}

extension [CoreIPC.Agent] {
    /// The team with another CLI in the Lead's place, as Core builds it for one hand-over.
    public func led(by lead: CoreIPC.LeadRequirement) -> Self {
        map { member in
            guard member.role == .lead else { return member }
            var member = member
            member.provider = lead.provider
            member.model = lead.model.isEmpty ? nil : lead.model
            member.effort = lead.effort.isEmpty ? nil : lead.effort
            member.fallbackClis = member.fallbackClis?.filter { $0.provider != lead.provider }
            return member
        }
    }
}

extension RustCoreClient {
    private struct NoteParams: Encodable { let thread, version: Int64; let key, text: String }

    private var conversation: CoreIPC.ConversationCapabilities? {
        health.conversationCapabilities.flatMap { $0.version == CoreIPC.ConversationCapabilities.supportedVersion ? $0 : nil }
    }

    public var supportsDirectChat: Bool { conversation?.direct == true }
    public var supportsLeadChange: Bool { conversation?.changeLead == true }
    public var supportsThreadNote: Bool { conversation?.note == true && health.supports("v1.thread_note") }
    /// Also covers writing to a team without an earlier chat: Core built both together.
    public var supportsTeamLeadChoice: Bool { Set(conversation?.teamLead ?? []).isSuperset(of: ["conversation", "preset"]) }
    public var supportsReadScopes: Bool { supportsProjectRead && Set(conversation?.readScopes ?? []).isSuperset(of: ["project", "all"]) }
    var supportsPreviewFrom: Bool { supportsDiscoveryPreview && conversation?.previewFrom == true }

    func check(_ options: CoreIPC.TurnOptions?) throws {
        guard let options else { return }
        if options.direct != nil, !supportsDirectChat { throw IPCError.unsupported("conversation_capabilities.direct") }
        if let lead = options.lead {
            guard supportsLeadChange else { throw IPCError.unsupported("conversation_capabilities.change_lead") }
            guard Self.validDiscoveryModel(lead.model) else { throw IPCError.invalidRequest }
        }
        if let text = options.text {
            guard supportsTeamLeadChoice else { throw IPCError.unsupported("conversation_capabilities.team_lead") }
            guard Self.fitsDiscoveryText(text) else { throw IPCError.invalidRequest }
        }
        if options.teamLead != nil, !supportsTeamLeadChoice { throw IPCError.unsupported("conversation_capabilities.team_lead") }
    }

    /// Saves the person's own note. Empty text removes it. Local only.
    public func saveThreadNote(thread: Int64, version: Int64, key: String, text: String) async throws -> CoreIPC.DiscoveryReceipt {
        guard supportsThreadNote else { throw IPCError.unsupported("v1.thread_note") }
        guard thread > 0, version >= 0, Self.validDiscoveryKey(key), text.utf8.count <= CoreIPC.ThreadNote.maxBytes, !text.contains("\0") else {
            throw IPCError.invalidRequest
        }
        let receipt: CoreIPC.DiscoveryReceipt = try await call("v1.thread_note", NoteParams(thread: thread, version: version, key: key, text: text))
        guard receipt.thread == thread, receipt.version >= 0 else { throw IPCError.invalidResponse }
        return receipt
    }
}
