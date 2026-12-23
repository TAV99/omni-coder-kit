import Foundation

/// A new run as the person configured it. Validation mirrors Core's rules so invalid input stays editable.
public struct RunDraft: Sendable, Equatable {
    public var goal: String
    public var preset: String
    public var team: [CoreIPC.Agent]
    public var mode: DesktopMode
    /// Project-relative test file. Required by develop and coordinate.
    public var test: String
    public var manualRecovery: Bool
    /// P8: the Lead may ask typed questions before the first plan.
    public var askQuestions: Bool
    /// P12: the Lead may ask for read-only local lookups while planning. Off by default.
    public var localTools: Bool
    /// P13: the Lead may restructure unfinished tasks between waves after your review. Off by default.
    public var structuralReplans: Bool = false
    /// P14: reviewed note versions the Lead may read, in priority order. Empty on every new draft.
    public var leadNotes: [CoreIPC.NoteRef] = []
    /// D/E/F: scheduling, worker context and workspace. Nil on every new draft, so nothing is sent.
    public var executionPolicy: CoreIPC.ExecutionPolicy? = nil
    /// B1a: kept apart from the schedule, which most runs never set. Nil sends nothing.
    public var autonomy: CoreIPC.Autonomy? = nil
    /// The stopped run this draft repeats, for the sheet's label only. Never sent.
    public var repeatsRun: String? = nil

    public init(goal: String = "", preset: String, team: [CoreIPC.Agent], mode: DesktopMode = .rehearse,
                test: String = "", manualRecovery: Bool = false, askQuestions: Bool = false, localTools: Bool = false) {
        self.localTools = localTools
        self.goal = goal
        self.preset = preset
        self.team = team
        self.mode = mode
        self.test = test
        self.manualRecovery = manualRecovery
        self.askQuestions = askQuestions
    }

    /// A new draft that repeats a stopped run, so only what has to change is edited before a
    /// fresh plan review. The team is the run's own snapshot, not the preset as it is now.
    /// Lead questions and local lookups are not kept by Core's run record, so they start off.
    public init(repeating state: DesktopState) {
        self.init(goal: state.run.goal, preset: "", team: state.facts.team, mode: state.facts.mode,
                  test: state.facts.test ?? "", manualRecovery: state.facts.manualRecovery)
        structuralReplans = state.structuralReplans
        leadNotes = state.leadNotes
        use(policy: state.executionPolicy)
        repeatsRun = state.run.id
    }

    mutating func use(policy: CoreIPC.ExecutionPolicy?) {
        autonomy = policy?.autonomy
        executionPolicy = policy?.withoutAutonomy
    }

    /// What Core receives. Only a coordinated run has a schedule or a profile.
    public var submittedPolicy: CoreIPC.ExecutionPolicy? {
        mode == .coordinate ? .composed(executionPolicy, autonomy: autonomy) : nil
    }

    private static func grants(_ agent: CoreIPC.Agent) -> [String] {
        ([agent.scope ?? ""] + (agent.editFiles ?? []) + (agent.createFiles ?? [])).filter { !$0.isEmpty }
    }

    private static func isRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }

    /// Problems in Vietnamese, in the order the sheet shows them. Empty means Core may accept it.
    public var problems: [String] {
        var issues: [String] = []
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if goal.isEmpty { issues.append("Nhập mục tiêu.") }
        if goal.contains("\0") { issues.append("Mục tiêu chứa ký tự không hợp lệ.") }
        if goal.utf8.count > 8192 { issues.append("Mục tiêu dài quá 8192 byte.") }
        if team.contains(where: { $0.connection != "cli" }) { issues.append("Mọi agent phải dùng CLI.") }
        if team.filter({ $0.role == .lead }).count != 1 { issues.append("Đội cần đúng một Lead.") }
        if team.filter({ $0.role == .reviewer }).count != 1 { issues.append("Đội cần đúng một reviewer.") }
        let workerCount = team.filter { $0.role == .worker }.count
        if workerCount == 0 { issues.append("Đội cần ít nhất một worker.") }
        if workerCount > 4 { issues.append("Đội có tối đa bốn worker.") }
        if let agent = team.first(where: { !$0.pinsMatchSkills }) {
            issues.append("Skill đã ghim của \(agent.name) không khớp danh sách skill. Ghim lại bằng lệnh pin-skills trong terminal.")
        }
        let names = team.map { $0.name.lowercased() }
        if Set(names).count != names.count || names.contains("core") { issues.append("Tên agent phải khác nhau và không dùng “Core”.") }
        // Rehearsal drops every file grant, so only modes that call the reviewer check its scope.
        if mode != .rehearse, let reviewer = team.first(where: { $0.role == .reviewer && !$0.readScope.isEmpty }),
           !CoreIPC.Agent.isReadScope(reviewer.readScope) {
                issues.append("Phạm vi đọc của \(reviewer.name) phải là tệp hoặc thư mục tương đối trong dự án, không bắt đầu bằng dấu chấm.")
        }
        let editors = team.filter { $0.permission == .edit }
        switch mode {
        case .rehearse:
            break
        case .live:
            if !editors.isEmpty || team.contains(where: { !($0.editFiles ?? []).isEmpty || !($0.createFiles ?? []).isEmpty }) {
                issues.append("Live chỉ trả văn bản. Bỏ quyền sửa tệp hoặc chọn Phát triển.")
            }
        case .develop, .coordinate:
            if !Self.isRelative(test.trimmingCharacters(in: .whitespaces)) {
                issues.append("Nhập tệp test tương đối trong dự án.")
            }
            if editors.isEmpty { issues.append("Cần ít nhất một worker có quyền sửa.") }
            for editor in editors {
                let count = Self.grants(editor).count
                if count < 1 || count > 12 { issues.append("\(editor.name) cần 1–12 đường dẫn được cấp.") }
            }
        }
        let shared = team.flatMap { $0.sharedFiles ?? [] }
        if !shared.isEmpty {
            if mode != .coordinate { issues.append("Chỉ chế độ Điều phối cho phép tệp dùng chung.") }
            else {
                for path in Set(shared) where team.filter({ ($0.sharedFiles ?? []).contains(path) && $0.permission == .edit }).count != 2 {
                    issues.append("\(path) phải được đúng hai worker sửa cùng khai báo dùng chung.")
                }
            }
        }
        for agent in team {
            for fallback in agent.fallbackWorkers ?? [] {
                guard mode == .coordinate else { issues.append("Worker dự phòng chỉ dùng ở chế độ Điều phối."); break }
                let target = team.first { $0.name == fallback }
                if target?.role != .worker || fallback == agent.name || target?.permission != agent.permission {
                    issues.append("\(agent.name): \(fallback) không phải worker cùng quyền.")
                }
            }
        }
        if manualRecovery && mode != .coordinate { issues.append("Khôi phục thủ công chỉ có ở chế độ Điều phối.") }
        if !leadNotes.isEmpty && mode == .rehearse { issues.append("Diễn tập không gửi ghi chú cho Lead. Chọn chế độ khác hoặc bỏ ghi chú.") }
        if leadNotes.count > CoreIPC.maxLeadNotes { issues.append("Chọn tối đa \(CoreIPC.maxLeadNotes) ghi chú.") }
        if structuralReplans && mode != .coordinate { issues.append("Đổi cấu trúc đồ thị chỉ có ở chế độ Điều phối.") }
        if let policy = executionPolicy {
            if mode != .coordinate { issues.append("Lịch thực thi chỉ có ở chế độ Điều phối.") }
            if let n = policy.maxParallel, !CoreIPC.ExecutionPolicy.parallelRange.contains(n) { issues.append("Số tác vụ song song phải từ 1 đến 4.") }
            if let n = policy.maxWorkerBytes, !CoreIPC.ExecutionPolicy.workerBytesRange.contains(n) {
                issues.append("Giới hạn đầu vào worker phải từ 1024 đến 262144 byte.")
            }
            if !(policy.providerLimits ?? [:]).allSatisfy({ Runtime(rawValue: $0.key) != nil && CoreIPC.ExecutionPolicy.parallelRange.contains($0.value) }) {
                issues.append("Giới hạn theo CLI phải từ 1 đến 4 tác vụ.")
            }
            if let budget = policy.runBudget, !budget.isValid {
                issues.append("\(RunBudgetText.title) cần \(CoreIPC.RunBudget.callsRange.lowerBound)–\(CoreIPC.RunBudget.callsRange.upperBound) lượt gọi và \(CoreIPC.RunBudget.retriesRange.lowerBound)–\(CoreIPC.RunBudget.retriesRange.upperBound) lần tự thử lại.")
            }
            if !policy.isRepresentable {
                issues.append("Lịch thực thi có thiết lập bản app này không hiểu: \(policy.unrepresentable.joined(separator: ", ")).")
            }
            if policy.isIsolated && policy.workerContext != .task {
                issues.append("Không gian cô lập cần ngữ cảnh worker “Chỉ tệp của tác vụ”.")
            }
            if let tools = policy.workerTools {
                if !policy.isIsolated { issues.append("Công cụ worker chỉ chạy trong không gian cô lập.") }
                if tools.versions.isEmpty { issues.append("Chưa ghim phiên bản CLI nào cho công cụ worker.") }
                if !tools.isValid && !tools.versions.isEmpty { issues.append("Phiên bản ghim, số lần gọi hoặc thời gian mỗi lần gọi nằm ngoài phạm vi Core chấp nhận.") }
            }
            if policy.usesArtifacts && policy.workerTools == nil { issues.append("Artifact riêng cần bật công cụ worker.") }
        }
        if localTools && mode == .rehearse { issues.append("Diễn tập không chạy công cụ cục bộ. Tắt tuỳ chọn tra cứu hoặc chọn chế độ khác.") }
        return issues
    }

    /// The problems that come only from the optional features, which the sheet keeps folded.
    public var advancedProblems: [String] {
        var plain = self
        plain.manualRecovery = false
        plain.askQuestions = false
        plain.localTools = false
        plain.structuralReplans = false
        plain.leadNotes = []
        plain.executionPolicy = nil
        let basic = plain.problems
        return problems.filter { !basic.contains($0) }
    }

    /// The exact team Core receives. A rehearsal keeps only names, roles and providers.
    public var submittedTeam: [CoreIPC.Agent] {
        mode == .rehearse ? team.map { CoreIPC.Agent(name: $0.name, role: $0.role, provider: $0.provider) } : team
    }

    public var coreMode: CoreIPC.Mode {
        let suite = test.trimmingCharacters(in: .whitespaces)
        return switch mode {
        case .rehearse: .rehearse
        case .live: .live
        case .develop: .develop(test: suite)
        case .coordinate: .coordinate(test: suite)
        }
    }

    public func job(key: String, project: URL) throws -> CoreIPC.Job {
        guard problems.isEmpty else { throw IPCError.invalidRequest }
        return try CoreIPC.Job(key: key, project: project, goal: goal.trimmingCharacters(in: .whitespacesAndNewlines),
                               team: submittedTeam, mode: coreMode, interactive: true,
                               manualRecovery: manualRecovery && mode == .coordinate,
                               interactiveQuestions: askQuestions, localTools: localTools,
                               structuralReplans: structuralReplans && mode == .coordinate,
                               leadNotes: mode == .rehearse ? [] : leadNotes,
                               executionPolicy: submittedPolicy)
    }
}
