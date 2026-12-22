import OmniCore

/// One-line descriptions of a new run, for the parts of the sheet that stay folded.
enum RunSummaryText {
    static func how(_ draft: RunDraft) -> String {
        switch draft.mode {
        case .rehearse: return "\(draft.mode.title) · không gọi CLI"
        case .live: return "\(draft.mode.title) · chỉ trả lời bằng văn bản"
        case .develop, .coordinate:
            let test = draft.test.trimmingCharacters(in: .whitespacesAndNewlines)
            let editors = draft.team.filter { $0.role == .worker && $0.permission == .edit }
            let files = Set(editors.flatMap { $0.editTargets + ($0.sharedFiles ?? []) })
            return [draft.mode.title,
                    test.isEmpty ? "chưa có tệp test" : test,
                    editors.isEmpty ? "chưa có worker sửa tệp" : "\(editors.count) worker sửa \(files.count) tệp"]
                .joined(separator: " · ")
        }
    }

    /// The first thing that still stops this run, or nil when it can be created.
    static func blocker(_ draft: RunDraft?, policyAccepted: Bool, connected: Bool) -> String? {
        guard let draft else { return "Chọn đội để tiếp tục." }
        let problems = draft.problems
        if let first = problems.first {
            return problems.count == 1 ? first : "\(first) Còn \(problems.count - 1) mục khác."
        }
        if !policyAccepted { return "Xem lại lịch thực thi trong Tùy chọn nâng cao." }
        return connected ? nil : "Chưa kết nối Core nên chưa tạo được run."
    }

    static func advanced(_ draft: RunDraft) -> String {
        var on: [String] = []
        if draft.askQuestions { on.append("Lead hỏi lại") }
        if draft.localTools { on.append("tra cứu cục bộ") }
        if draft.structuralReplans { on.append("đổi cấu trúc đồ thị") }
        if !draft.leadNotes.isEmpty { on.append("\(draft.leadNotes.count) ghi chú") }
        if draft.manualRecovery { on.append("khôi phục thủ công") }
        if draft.executionPolicy != nil { on.append("lịch tự đặt") }
        return on.isEmpty ? "Đang dùng mặc định" : "Đang bật: " + on.joined(separator: " · ")
    }

    /// What the agent may touch in this mode. Nil when the mode or role sends no file grant.
    static func files(_ agent: CoreIPC.Agent, mode: DesktopMode) -> String? {
        switch agent.role {
        case .lead: return nil
        case .reviewer: return mode == .rehearse || agent.readScope.isEmpty ? nil : "đọc: \(agent.readScope)"
        case .worker:
            guard mode.allowsEdits, agent.permission == .edit else { return nil }
            return agent.editTargets.isEmpty && (agent.sharedFiles ?? []).isEmpty
                ? "chưa cấp tệp nào" : DesignReviewText.grantsSummary(for: agent)
        }
    }
}
