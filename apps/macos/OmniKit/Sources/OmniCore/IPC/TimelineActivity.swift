import Foundation

/// Activity rows from `v1.timeline`. Text is built from Core's selected fields only,
/// never from event messages. An unfamiliar kind is shown by its name.
extension CoreIPC.TimelineItem {
    public func activity(in run: CoreIPC.Run) -> LogEntry {
        let actor: LogActor
        if agent == "Core" { actor = .omni }
        else if agent == "Human" { actor = .you }
        else if run.team.contains(where: { $0.name == agent && $0.role == .lead }) { actor = .lead }
        else { actor = .role(name: agent) }
        return LogEntry(seq: UInt64(clamping: seq), at: at, actor: actor, kind: category, text: text)
    }

    private var quotaSubject: String { QuotaText.subject(role: data["role"]?.string, task: data["task_id"]?.string) }

    private static func cli(_ provider: String?) -> String {
        switch provider {
        case "codex": "Codex CLI"
        case "claude": "Claude Code"
        case "agy": "Antigravity CLI"
        default: provider ?? "CLI"
        }
    }

    private static func clock(_ seconds: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .omitted, time: .shortened)
    }

    private var replanRequest: String { data["request_id"]?.string ?? "?" }

    private var toolName: String { ToolText.name(data["adapter"]?.string ?? "?", data["operation"]?.string ?? "?") }
    private var toolRequest: String { data["request_id"]?.string ?? "?" }

    private var task: String { data["id"]?.string ?? data["task_id"]?.string ?? "?" }

    /// The profile that decided instead of the person, or nil for a decision of their own.
    private var profile: String? {
        guard data["decided_by"]?.string == "profile" else { return nil }
        let name = data["profile"]?.string ?? "?"
        return CoreIPC.Autonomy(rawValue: name).map(AutonomyText.name) ?? name
    }

    var category: LogKind {
        switch kind {
        case "task_failed" where data["reason"]?.string == "quota": .quota
        case "cli_observation" where data["outcome"]?.string == "quota": .quota
        case "replan_requested" where data["request_id"] != nil: .command
        case "failed", "worker_failed", "task_failed", "build_failed", "tests_failed", "interrupted", "conflict_detected": .error
        case "task_graph", "replan_requested", "graph_revised", "correction_plan", "plan_restored": .plan
        case "task_started", "task_reused", "task_completed", "task_blocked", "workspace_opened": .dispatch
        case "review_approved", "review_rejected", "needs_fix", "tests_passed", "build_passed": .check
        case "workspace_merged", "file_overlap", "file_merged": .proposal
        case "plan_approved", "candidate_accepted", "candidate_rejected", "integrated", "recovery_selected",
             "git_prepared", "git_committed", "github_pending", "github_verified": .approval
        case "github_observed": .check
        case "github_refresh_failed": .error
        case "quota_observed", "quota_wait_started", "quota_retry_claimed", "quota_wait_ended": .quota
        case "quota_policy_changed": .command
        case "replan_proposed": .plan
        case "replan_applied" where profile != nil: .plan
        case "replan_applied", "replan_rejected": .approval
        case "replan_expired": .attention
        case "tool_requested": .attention
        case "tool_decided": data["decision"]?.string == "expired" ? .attention : .approval
        case "tool_started": .run
        case "tool_finished": data["state"]?.string == "succeeded" ? .check : .error
        case "steer_decided", "steer_applied": .approval
        case "steer_proposed": .plan
        case "steer_expired": .attention
        case "steer_requested": .command
        case "correction_requested" where profile != nil: .dispatch
        case "correction_proposed": .check
        case "plan_change_requested", "correction_requested", "pause_task", "resume_task", "stop_turn", "cancel_task": .command
        case "awaiting_input", "awaiting_human", "role_switched": .attention
        case "cli_observation", "turn_finished": .run
        default: .run
        }
    }

    var text: String {
        let version = data["version"]?.int.map(String.init) ?? "?"
        switch kind {
        case "started": return "Bắt đầu run"
        case "plan_restored": return "Dùng lại kế hoạch đã duyệt của run trước"
        case "awaiting_input":
            switch data["kind"]?.string {
            case "plan": return "Chờ bạn duyệt kế hoạch v\(version)"
            case "recovery": return "Chờ bạn chọn cách khôi phục \(task)"
            case "correction": return "Chờ bạn chọn mục cần sửa"
            case "steering": return "Chờ bạn quyết định đổi chỉ dẫn \(task)"
            case "tool": return "Chờ bạn quyết định một lần tra cứu của Lead"
            default: return "Chờ bạn quyết định"
            }
        case "quota_policy_changed":
            return "Bạn đặt chờ hạn mức: \(QuotaText.limit(data["max_wait_seconds"]?.int ?? 0))"
        case "quota_observed":
            let reset = data["reset_at"]?.int.map { " · hồi lúc " + Self.clock($0) } ?? " · không rõ lúc hồi"
            return "\(Self.cli(data["provider"]?.string)) báo hết hạn mức cho \(quotaSubject)\(reset)"
        case "quota_wait_started":
            let reset = data["reset_at"]?.int.map { " tới " + Self.clock($0) } ?? ""
            return "Core chờ \(Self.cli(data["provider"]?.string)) hồi hạn mức\(reset) cho \(quotaSubject)"
        case "quota_retry_claimed": return "Core thử lại \(Self.cli(data["provider"]?.string)) một lần cho \(quotaSubject)"
        case "quota_wait_ended":
            return "Hết chờ \(Self.cli(data["provider"]?.string)): \(QuotaText.state(data["state"]?.string ?? "?"))"
        // P12: only Core's summary fields. Argument values, paths and output never reach the export.
        case "tool_requested": return "Lead xin tra cứu bằng \(toolName) (\(toolRequest))"
        case "tool_decided":
            switch data["decision"]?.string {
            case "allow_once": return "Bạn cho phép \(toolRequest) chạy một lần"
            case "deny": return "Bạn từ chối \(toolRequest)"
            default: return "\(toolRequest) hết hạn: công cụ hoặc tệp đầu vào đã đổi, Core không chạy"
            }
        case "tool_started": return "Core chạy công cụ cho \(toolRequest) trong sandbox"
        case "tool_finished": return "\(toolRequest): \(ToolText.state(data["state"]?.string ?? "?"))"
        case "steer_requested": return "Bạn yêu cầu đổi chỉ dẫn \(task)"
        case "steer_proposed": return "Lead đề xuất chỉ dẫn mới cho \(task)"
        case "steer_decided": return data["decision"]?.string == "reject" ? "Bạn từ chối chỉ dẫn mới cho \(task)" : "Bạn chấp nhận chỉ dẫn mới cho \(task)"
        case "steer_applied": return "Áp dụng chỉ dẫn mới cho \(task)"
        case "steer_expired":
            let request = data["request_id"]?.string.map { " \($0)" } ?? ""
            return data["reason"]?.string == "stale_target"
                ? "Yêu cầu đổi chỉ dẫn\(request) hết hạn: tác vụ đã bắt đầu hoặc kế hoạch đã đổi"
                : "Yêu cầu đổi chỉ dẫn\(request) hết hạn: Lead không đề xuất được"
        case "plan_approved": return "Bạn duyệt kế hoạch v\(version)"
        case "plan_change_requested": return "Bạn yêu cầu sửa kế hoạch v\(version)"
        case "recovery_selected": return "Bạn chọn \(data["worker"]?.string ?? "?") cho \(task)"
        case "correction_requested" where profile != nil:
            let findings = data["finding_ids"]?.strings.joined(separator: ", ") ?? ""
            return "Core tự gửi yêu cầu sửa vòng \(data["round"]?.int ?? 0) theo mức \(profile!)" + (findings.isEmpty ? "" : ": \(findings)")
        case "correction_proposed": return "Core xét yêu cầu sửa của reviewer"
        case "correction_requested":
            let findings = data["finding_ids"]?.strings.joined(separator: ", ") ?? ""
            return "Bạn gửi yêu cầu sửa \(task)" + (findings.isEmpty ? "" : ": \(findings)")
        case "pause_task": return "Bạn giữ kết quả của \(task)"
        case "resume_task": return "Bạn thả kết quả của \(task)"
        case "stop_turn": return "Bạn dừng lượt của \(task)"
        case "cancel_task": return "Bạn hủy tác vụ \(task)"
        case "task_graph": return "Lead lập đồ thị \(data["task_count"]?.int ?? 0) tác vụ"
        case "workspace_opened": return "Mở workspace lần \(data["attempt"]?.int ?? attempt ?? 0)"
        case "task_started":
            let executor = data["executor"]?.string ?? agent
            let owner = data["owner"]?.string
            let substitute = owner.map { $0 == executor ? "" : " thay \($0)" } ?? ""
            let wave = data["wave"]?.int.map { " · đợt \($0)" } ?? ""
            return "\(task) bắt đầu · \(executor)\(substitute)\(wave) · lần \(data["task_attempt"]?.int ?? 1)"
        case "task_completed": return "\(task) xong"
        case "task_failed": return "\(task) lỗi · \(Self.reason(data["reason"]?.string))"
        case "task_blocked": return "\(task) bị chặn"
        case "task_reused": return "\(task) dùng lại checkpoint còn hợp lệ"
        case "graph_revised":
            let changes = (data["changes"]?.array ?? []).map { change in
                let id = change["id"]?.string ?? "?"
                let worker = change["worker"]?.string ?? "?"
                let from = change["from_worker"]?.string
                return from == nil || from == worker ? "\(id) → \(worker)" : "\(id) → \(worker) (từ \(from!))"
            }
            let left = data["retries_remaining"]?.int.map { " · còn \($0) lần sửa đồ thị" } ?? ""
            return "Đồ thị sửa: " + changes.joined(separator: ", ") + left
        case "correction_plan": return "Lead chọn làm lại: " + (data["redo"]?.strings.joined(separator: ", ") ?? "")
        // P13: IDs, versions and counts only. The request text and proposal stay private.
        case "replan_requested" where data["request_id"] != nil:
            let who = agent == "Human" ? "Bạn" : "Lead"
            return "\(who) đề xuất đổi cấu trúc đồ thị (\(replanRequest))"
        case "replan_proposed":
            let from = data["base_graph_version"]?.int ?? data["version"]?.int ?? 0
            let counts = [("thêm", "added"), ("đổi", "changed"), ("làm lại", "invalidated")].compactMap { word, key in
                (data[key]?.strings.count).flatMap { $0 > 0 ? "\(word) \($0)" : nil }
            }
            let tasks = data["task_count"]?.int.map { " · \($0) tác vụ" } ?? ""
            return "Đề xuất \(replanRequest) chờ duyệt: đồ thị v\(from) → v\(from + 1)\(tasks)"
                + (counts.isEmpty ? "" : " · " + counts.joined(separator: ", "))
        case "replan_applied" where profile != nil:
            return "Core tự chấp nhận \(replanRequest) theo mức \(profile!): đồ thị v\(data["graph_version"]?.int ?? 0)"
        case "replan_applied":
            return "Bạn chấp nhận \(replanRequest): đồ thị v\(data["graph_version"]?.int ?? 0)"
        case "replan_rejected":
            return "Bạn từ chối \(replanRequest), giữ đồ thị v\(data["graph_version"]?.int ?? data["version"]?.int ?? 0)"
        case "replan_expired":
            return "\(replanRequest) hết hạn, giữ đồ thị v\(data["graph_version"]?.int ?? data["version"]?.int ?? 0)"
        case "replan_requested":
            // Core sends a map of task ID to failure reason.
            let failed: String = if case .object(let map)? = data["failed"] {
                map.keys.sorted().map { "\($0) (\(Self.reason(map[$0]?.string)))" }.joined(separator: ", ")
            } else {
                data["failed"]?.strings.joined(separator: ", ") ?? ""
            }
            let left = data["retries_remaining"]?.int.map { " · còn \($0) lần sửa đồ thị" } ?? ""
            return "Core nhờ Lead lập lại kế hoạch cho \(failed)" + left
        case "cli_observation":
            let role = Self.role(data["role"]?.string)
            let provider = Self.provider(data["provider"]?.string)
            if data["skipped"]?.bool == true { return "\(role): bỏ qua \(provider) vì đã hết hạn mức trong run" }
            let elapsed = data["elapsed_ms"]?.int.map { " · \(Self.seconds($0))" } ?? ""
            return "\(role) · \(provider) · \(Self.outcome(data["outcome"]?.string))\(elapsed)"
        case "role_switched":
            let role = Self.role(data["role"]?.string)
            let from = Self.provider(data["from_provider"]?.string)
            let to = Self.provider(data["provider"]?.string)
            let left = data["remaining"]?.int.map { " · còn \($0) tuyến dự phòng" } ?? ""
            return "\(role) chuyển từ \(from) sang \(to) · \(Self.outcome(data["reason"]?.string))\(left)"
        case "turn_finished":
            let elapsed = data["elapsed_ms"]?.int.map { " · \(Self.seconds($0))" } ?? ""
            return "\(task) xong lượt · \(Self.provider(data["provider"]?.string))\(elapsed)"
        case "file_overlap":
            return "Tệp dùng chung \(data["path"]?.string ?? "?"): \(data["first"]?.string ?? "?") và \(data["second"]?.string ?? "?")"
        case "conflict_detected": return "Xung đột ở \(data["path"]?.string ?? "?")"
        case "file_merged":
            let method = data["method"]?.string == "editor" ? "người sửa thứ hai giải" : "gộp ba chiều"
            return "Đã gộp \(data["path"]?.string ?? "?") · \(method)"
        case "workspace_merged": return "Gộp workspace · \(data["files"]?.int ?? data["files"]?.count ?? 0) tệp"
        case "build_passed": return "Build đạt"
        case "build_failed": return "Build lỗi"
        case "tests_passed": return "Test đạt" + (data["test"]?.string.map { " · \($0)" } ?? "")
        case "tests_failed": return "Test lỗi"
        case "review_approved": return "Reviewer duyệt"
        case "review_rejected": return "Reviewer từ chối"
        case "needs_fix": return "Reviewer yêu cầu sửa"
        case "worker_failed": return "Worker lỗi"
        case "worker_question", "worker_peer_checked", "worker_lead_answer", "worker_escalated", "worker_answer":
            return WorkerDialogueText.eventSummary(kind, taskID: data["task_id"]?.string)
        case "paused": return "Run tạm dừng"
        case "resumed": return "Run chạy tiếp"
        case "cancelling": return "Đang hủy run"
        case "cancelled": return "Run đã hủy"
        case "failed": return "Run lỗi"
        case "interrupted": return "Run bị ngắt"
        case "awaiting_human": return "Chờ bạn xem kết quả"
        case "candidate_accepted": return "Bạn chấp nhận cả ứng viên"
        case "candidate_rejected": return "Bạn từ chối cả ứng viên"
        case "integrated": return "Đã tích hợp qua terminal"
        case "git_prepared":
            return "Terminal chuẩn bị nhánh \(data["branch"]?.string ?? "?") từ \(Self.short(data["head"]?.string))"
        case "github_pending", "github_verified":
            let what = data["kind"]?.string == "release" ? "release nháp" : "PR nháp"
            let target = "\(data["repo"]?.string ?? "?") · \(data["reference"]?.string ?? "?")"
            return kind == "github_pending"
                ? "Terminal gửi \(what) lên \(target) · chưa rõ kết quả"
                : "Đã thấy \(what) trên \(target)"
        case "github_observed", "github_refresh_failed":
            let target = data["kind"]?.string == "release" ? "release" : "PR"
            guard kind == "github_observed" else {
                return "Làm mới \(target) trên GitHub lỗi: \(Self.tracking(data["reason"]?.string))"
            }
            var parts = ["\(target): \(Self.remoteState(data["state"]?.string, prerelease: data["prerelease"]?.bool == true))"]
            if let review = data["review"]?.string { parts.append("review \(Self.review(review))") }
            if let ci = data["ci"]?["state"]?.string { parts.append("CI \(Self.ci(ci))") }
            if data["base_changed"]?.bool == true { parts.append("nhánh đích đã tiến") }
            return "Đã quan sát " + parts.joined(separator: " · ")
        case "git_committed":
            return "Đã tạo nhánh \(data["branch"]?.string ?? "?") · commit \(Self.short(data["commit"]?.string))"
        default: return kind
        }
    }

    /// GitHub states as observed. A published release is publication, a merged PR is not local integration.
    public static func remoteState(_ state: String?, prerelease: Bool = false) -> String {
        switch state {
        case "draft": "nháp"
        case "open": "đang mở"
        case "closed": "đã đóng"
        case "merged": "đã merge"
        case "published": prerelease ? "đã phát hành (prerelease)" : "đã phát hành"
        default: state ?? "?"
        }
    }

    public static func review(_ value: String?) -> String {
        switch value {
        case "approved": "đã duyệt"
        case "changes_requested": "yêu cầu sửa"
        case "review_required": "cần review"
        default: "chưa rõ"
        }
    }

    /// Never reads a skipped or partial summary as passing.
    public static func ci(_ state: String?) -> String {
        switch state {
        case "passed": "đạt"
        case "failed": "có check lỗi"
        case "pending": "đang chạy"
        case "none": "không có check"
        case "skipped": "chỉ có check bị bỏ qua"
        case "partial": "một phần, có check bị bỏ qua"
        default: "chưa rõ"
        }
    }

    public static func tracking(_ reason: String?) -> String {
        switch reason {
        case "repository_unavailable": "không đọc được repo"
        case "repository_changed": "repo đã đổi"
        case "pr_unverified": "không xác minh được PR"
        case "head_changed": "PR có commit mới, không còn là bản đã review"
        case "base_retargeted": "PR đã đổi nhánh đích"
        case "release_unverified": "không xác minh được release"
        case "tag_changed": "tag không còn trỏ tới commit đã review"
        case "release_replaced": "release đã bị thay bằng release khác"
        default: reason ?? "không rõ lý do"
        }
    }

    static func short(_ hash: String?) -> String { hash.map { String($0.prefix(12)) } ?? "?" }

    public static func provider(_ raw: String?) -> String {
        switch raw {
        case "codex": "Codex CLI"
        case "claude": "Claude Code"
        case "agy": "Antigravity CLI"
        case let other?: other
        case nil: "?"
        }
    }

    static func role(_ raw: String?) -> String {
        switch raw {
        case "lead": "Lead"
        case "reviewer": "Reviewer"
        case "worker": "Worker"
        case let other?: other
        case nil: "?"
        }
    }

    /// Transport outcomes only. A response is not review evidence.
    public static func outcome(_ raw: String?) -> String {
        switch raw {
        case "response": "có phản hồi"
        case "quota": "hết hạn mức"
        case "timeout": "quá thời gian"
        case "auth_required": "cần đăng nhập"
        case "missing_cli": "không thấy CLI"
        case "model_unavailable": "model không dùng được"
        case "incomplete": "phản hồi dở dang"
        case "provider_error": "CLI lỗi"
        case "refused": "CLI từ chối"
        case let other?: other
        case nil: "chưa rõ"
        }
    }

    static func reason(_ raw: String?) -> String {
        switch raw {
        case "quota": "hết hạn mức CLI"
        case "timeout": "quá thời gian"
        case "invalid_output": "kết quả không hợp lệ"
        case "worker_error": "worker lỗi"
        case let other?: other
        case nil: "lỗi"
        }
    }

    static func seconds(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
    }
}
