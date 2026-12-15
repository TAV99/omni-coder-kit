import OmniCore

/// Narrows the activity log. Order is never changed.
public struct ActivityFilter: Equatable, Sendable {
    public var actor: String?
    public var kind: LogKind?
    public var search: String

    public init(actor: String? = nil, kind: LogKind? = nil, search: String = "") {
        self.actor = actor
        self.kind = kind
        self.search = search
    }

    public func apply(_ entries: [LogEntry]) -> [LogEntry] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return entries.filter { entry in
            (actor == nil || entry.actor.displayName == actor)
                && (kind == nil || entry.kind == kind)
                && (query.isEmpty || entry.text.localizedStandardContains(query))
        }
    }
}

/// Where the person stopped reading. Nil means following live.
public struct ReadingPosition: Equatable, Sendable {
    public var lastSeen: UInt64?

    public init(lastSeen: UInt64?) {
        self.lastSeen = lastSeen
    }

    public func unread(in entries: [LogEntry]) -> Int {
        guard let lastSeen else { return 0 }
        return entries.count { $0.seq > lastSeen }
    }
}

extension LogActor {
    public var displayName: String {
        switch self {
        case .you: "Bạn"
        case .lead: "AI Lead"
        case .omni: "Omni"
        case .role(let name): name
        }
    }
}

extension LogKind {
    public var title: String {
        switch self {
        case .run: "Run"
        case .plan: "Kế hoạch"
        case .approval: "Quyết định"
        case .dispatch: "Giao việc"
        case .command: "Lệnh"
        case .fileRead: "Đọc tệp"
        case .skill: "Skill"
        case .proposal: "Đề xuất"
        case .error: "Lỗi"
        case .attention: "Cần bạn"
        case .note: "Ghi chú"
        case .quota: "Hạn mức"
        case .check: "Kiểm tra"
        }
    }
}
