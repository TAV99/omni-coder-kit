import Foundation

/// P10: transient Lead reply previews and reviewed steering of unstarted tasks.
extension CoreIPC {
    /// One `v1.reply_preview` read. Text is untrusted, transient and never history.
    public struct ReplyPreview: Codable, Sendable, Equatable {
        public let id: Int64
        public let messageId: Int
        public let generation: Int
        public let revision: Int
        /// waiting, live, final, unavailable or discarded. Others read as unavailable.
        public let state: String
        public let text: String

        /// Text worth drawing under an unanswered question.
        /// Live text, or a final answer not yet read from the saved conversation.
        public var shows: Bool { (state == "live" || state == "final") && !text.isEmpty }
    }

    public struct SteerReceipt: Decodable, Sendable, Equatable {
        public let id: Int64
        public let requestId: String
        public let accepted: Bool
        public let replayed: Bool
    }
}

extension CoreIPC.Gate {
    public var isSteering: Bool { kind == "steering" }
}

/// Previews for one run, keyed by message ID. A newer generation replaces older text.
public struct PreviewBook: Codable, Sendable, Equatable {
    public let runID: Int64
    public private(set) var previews: [Int: CoreIPC.ReplyPreview] = [:]

    public init(runID: Int64) { self.runID = runID }

    /// Applies one read. Generation zero means Core restarted and lost transient text.
    /// Returns false when the read is older than what is shown and was ignored.
    @discardableResult
    public mutating func apply(_ preview: CoreIPC.ReplyPreview) -> Bool {
        guard preview.id == runID else { return false }
        if let old = previews[preview.messageId], preview.generation != 0,
           preview.generation < old.generation
            || (preview.generation == old.generation && preview.revision < old.revision) {
            return false
        }
        if preview.shows { previews[preview.messageId] = preview } else { previews[preview.messageId] = nil }
        return true
    }

    public mutating func drop(_ messageID: Int) { previews[messageID] = nil }
    public mutating func keep(only ids: Set<Int>) { previews = previews.filter { ids.contains($0.key) } }

    public func text(for messageID: Int) -> String? { previews[messageID]?.text }
}

/// A steering request whose receipt is unknown. Bound to its run; resent only by the person.
public struct PendingSteer: Codable, Sendable, Equatable {
    public let runID: Int64
    public let taskID: String
    public let text: String
    public let key: String
    public var problem: String?

    public static let maxTextBytes = 2048

    public static func fits(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.utf8.count <= maxTextBytes && !text.contains("\0")
    }
}

extension RustCoreClient {
    private struct PreviewParams: Encodable { let id: Int64; let messageId: Int }
    private struct SteerParams: Encodable { let id: Int64; let key, taskId, text: String }
    private struct DecideParams: Encodable {
        let id: Int64
        let key, requestId: String
        let version: Int
        let decision: String
    }

    /// Bounded to 16 KiB of text. Unknown states read as unavailable, never as text.
    public func replyPreview(_ id: Int64, messageID: Int) async throws -> CoreIPC.ReplyPreview {
        guard messageID > 0 else { throw IPCError.invalidRequest }
        let p: CoreIPC.ReplyPreview = try await call("v1.reply_preview", PreviewParams(id: id, messageId: messageID))
        guard p.id == id, p.messageId == messageID, p.generation >= 0, p.revision >= 0 else {
            throw IPCError.invalidResponse
        }
        let known = ["waiting", "live", "final", "unavailable", "discarded"].contains(p.state)
        var text = known ? p.text : ""
        if text.utf8.count > 16_384 {
            text = String(decoding: text.utf8.prefix(16_384), as: UTF8.self)
            while text.last == "\u{FFFD}" { text.removeLast() }
        }
        return .init(id: id, messageId: messageID, generation: p.generation, revision: p.revision,
                     state: known ? p.state : "unavailable", text: text)
    }

    /// Exactly the four fields Core accepts. The same key and text replay the original receipt.
    public func steer(_ id: Int64, key: String, taskID: String, text: String) async throws -> CoreIPC.SteerReceipt {
        let r: CoreIPC.SteerReceipt = try await call("v1.steer", SteerParams(id: id, key: key, taskId: taskID, text: text))
        guard r.id == id, r.accepted, !r.requestId.isEmpty else { throw IPCError.invalidResponse }
        return r
    }

    /// Accept or reject one proposal, bound to its request ID and proposal version.
    public func decideSteering(_ id: Int64, key: String, requestID: String, version: Int,
                               accept: Bool) async throws -> CoreIPC.SteerReceipt {
        let r: CoreIPC.SteerReceipt = try await call("v1.decide_steering", DecideParams(
            id: id, key: key, requestId: requestID, version: version, decision: accept ? "accept" : "reject"))
        guard r.id == id, r.accepted, r.requestId == requestID else { throw IPCError.invalidResponse }
        return r
    }

    /// One key per run, request, version and choice: a repeat replays, another choice is refused once closed.
    public static func steeringDecisionKey(run: Int64, requestID: String, version: Int, accept: Bool) -> String {
        let request = String(requestID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }.prefix(32))
        return "decide-\(run)-\(request)-v\(version)-\(accept ? "accept" : "reject")"
    }
}

/// The latest steering outcome Core recorded, read from the filtered timeline. History only.
public struct SteerOutcome: Codable, Sendable, Equatable {
    public let runID: Int64
    public let requestID: String
    public internal(set) var taskID: String?
    /// requested, proposed, decided, applied or expired.
    public let step: String
    public let decision: String?
    public let reason: String?

    public init?(runID: Int64, item: CoreIPC.TimelineItem) {
        guard item.kind.hasPrefix("steer_"), let request = item.data["request_id"]?.string else { return nil }
        self.runID = runID
        requestID = request
        taskID = item.data["task_id"]?.string
        step = String(item.kind.dropFirst(6))
        decision = item.data["decision"]?.string
        reason = item.data["reason"]?.string
    }

    /// The next step for the same request keeps the task named by an earlier one.
    public func followed(by next: SteerOutcome) -> SteerOutcome {
        var next = next
        if next.taskID == nil, next.requestID == requestID, next.runID == runID { next.taskID = taskID }
        return next
    }

    /// Plain words for the person. Never contains the private instructions.
    public var summary: String {
        let task = taskID.map { " cho \($0)" } ?? ""
        switch step {
        case "requested": return "Đã gửi yêu cầu đổi chỉ dẫn\(task). Core chờ đợt hiện tại xong rồi nhờ Lead đề xuất."
        case "proposed": return "Lead đã đề xuất chỉ dẫn mới\(task). Đang chờ bạn chấp nhận hoặc từ chối."
        case "decided" where decision == "reject": return "Bạn đã từ chối đề xuất\(task). Chỉ dẫn cũ được giữ."
        case "decided": return "Bạn đã chấp nhận đề xuất\(task)."
        case "applied": return "Chỉ dẫn mới\(task) đã được áp dụng. Kiểm tra và review vẫn chạy lại cho cả ứng viên."
        case "expired" where reason == "stale_target":
            return "Yêu cầu\(task) hết hạn vì tác vụ đã bắt đầu hoặc kế hoạch đã đổi. Chỉ dẫn cũ được giữ."
        case "expired": return "Lead không đề xuất được chỉ dẫn hợp lệ\(task). Yêu cầu hết hạn, chỉ dẫn cũ được giữ."
        default: return "Đổi chỉ dẫn\(task): \(step)"
        }
    }
}
