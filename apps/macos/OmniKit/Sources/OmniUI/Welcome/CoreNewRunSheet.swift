import OmniCore
import SwiftUI

/// A new real run, goal first. The team, mode and test come from the project's last accepted run,
/// and what is already settled stays folded behind a one-line summary.
/// The team is a snapshot. Nothing here changes the saved preset or any running job.
struct CoreNewRunSheet: View {
    let workspace: WorkspaceModel
    /// A stopped run to repeat. Its team snapshot is offered beside the saved presets.
    var seed: RunDraft? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var team: TeamChoice?
    @State private var draft: RunDraft?
    @State private var goal = ""
    @State private var submitting = false
    /// Why the last create did not start a run, shown here: the window's alert cannot
    /// appear over this sheet.
    @State private var refusal: String?
    @State private var defaults: RunDefaults?
    @State private var showsHow = false
    @State private var showsAdvanced = false
    /// The agent whose file grants are open for editing.
    @State private var editing: String?
    @FocusState private var goalFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("Mục tiêu", text: $goal, prompt: Text("Ví dụ: thêm xuất hóa đơn PDF cho đơn hàng đã thanh toán"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(3...6)
                    .focused($goalFocused)
            } header: {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Text("Run mới · \(workspace.projectName)").font(.title3).bold().foregroundStyle(.primary)
                    Text("Mục tiêu")
                }
            }
            if let refusal {
                Section {
                    Label(refusal, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text)
                }
            }
            Section {
                Picker("Đội", selection: $team) {
                    Text("Chọn preset").tag(TeamChoice?.none)
                    if let run = seed?.repeatsRun { Text("Đội của run #\(run)").tag(Optional(TeamChoice.run)) }
                    ForEach(workspace.teams, id: \.self) { Text($0).tag(Optional(TeamChoice.preset($0))) }
                }
                if team == .run, let run = seed?.repeatsRun {
                    Text("Đội, quyền tệp, chế độ, test, ghi chú và lịch thực thi lấy từ run #\(run). Lead hỏi lại và tra cứu công cụ bắt đầu tắt. Sửa phần cần đổi rồi tạo run; bạn vẫn duyệt kế hoạch mới.")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if workspace.teams.isEmpty, seed == nil {
                    Text("Chưa có preset. Tạo đội trong Đội & preset.").font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if let draft { roster(draft) }
            }
            if let draft { configuration(draft) }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) { status }
        // With its button bar this still fits a window at the 1024 × 720 minimum.
        .frame(width: 640, height: 600)
        .task(id: team) { await load() }
        .onAppear {
            goalFocused = true
            guard team == nil else { return }
            defaults = RunDefaults.load(project: workspace.canonicalProject)
            if let seed, seed.repeatsRun != nil { goal = seed.goal }
            team = Self.firstTeam(seed: seed, presets: workspace.teams, defaults: defaults)
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Hủy") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Tạo run") { Task { await submit() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(blocker != nil || submitting)
            }
        }
    }

    private var blocker: String? {
        RunSummaryText.blocker(current, policyAccepted: policyAccepted, connected: workspace.model.canSendCommands)
    }

    /// Always in view above the buttons: why the run cannot start yet, or what happens next.
    private var status: some View {
        VStack(spacing: 0) {
            Divider()
            Group {
                if let blocker {
                    Label(blocker, systemImage: "exclamationmark.circle")
                        .foregroundStyle(goal.isEmpty || draft == nil ? Palette.secondaryText : Tone.error.text)
                        .help(current?.problems.joined(separator: "\n") ?? "")
                } else {
                    Text("Chỉ dùng CLI đã cài, không có API trả phí. AI Lead lập kế hoạch rồi chờ bạn duyệt.")
                        .foregroundStyle(Palette.secondaryText)
                }
            }
            .font(.callout)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Metrics.lg)
            .padding(.vertical, Metrics.sm)
        }
        .background(.bar)
    }

    private var current: RunDraft? {
        guard var draft else { return nil }
        draft.goal = goal
        return draft
    }

    enum TeamChoice: Hashable {
        case run
        case preset(String)
    }

    /// A repeated run starts from itself, then the project's last preset while it still exists.
    /// Otherwise one saved team is the obvious choice; several still need a pick.
    static func firstTeam(seed: RunDraft?, presets: [String], defaults: RunDefaults?) -> TeamChoice? {
        if seed?.repeatsRun != nil { return .run }
        if let last = defaults?.preset, presets.contains(last) { return .preset(last) }
        return presets.count == 1 ? presets.first.map(TeamChoice.preset) : nil
    }

    private func load() async {
        var next: RunDraft?
        switch team {
        case .run?: next = seed
        case .preset(let name)?:
            next = await workspace.team(named: name).map { defaults?.draft(preset: name, team: $0) ?? RunDraft(preset: name, team: $0) }
        case nil: next = nil
        }
        guard var next else { draft = nil; return }
        // The sheet belongs to one project; a team change keeps the reviewed selection.
        if let draft {
            next.mode = draft.mode
            next.test = draft.test
            next.leadNotes = draft.leadNotes
            next.executionPolicy = draft.executionPolicy
        }
        // The first look opens whatever still needs the person.
        if draft == nil {
            showsHow = (defaults == nil && seed?.repeatsRun == nil) || (next.mode.needsTest && next.test.isEmpty)
        }
        draft = next
    }

    /// Something inside the folded options stops this run.
    private var advancedBlocks: Bool { current?.advancedProblems.isEmpty == false || !policyAccepted }

    /// The connection accepts the chosen policy for this team, pins and advertised bounds included.
    private var policyAccepted: Bool {
        guard let draft, draft.mode.needsTest else { return true }
        guard workspace.session.workerSupport.isolatedDefault else { return false }
        guard draft.mode == .coordinate, let policy = draft.executionPolicy else { return true }
        return workspace.session.workerSupport.issues(policy, team: draft.team).isEmpty
    }

    private func submit() async {
        guard let current, current.problems.isEmpty else { return }
        submitting = true
        refusal = nil
        // Invalid input or a Core refusal keeps the sheet open and editable.
        if await workspace.createRun(current) { dismiss() } else { refusal = Self.takeRefusal(from: workspace.model) }
        submitting = false
    }

    /// Moves a refused create's message from the window to this sheet, so it is shown once.
    @MainActor
    static func takeRefusal(from model: AppModel) -> String? {
        defer { model.dismissError() }
        return model.commandError
    }

    /// `shown` is the draft this form was drawn from. Bindings fall back to it when a team
    /// change or a failed reload replaces the draft while a row is still being torn down.
    @ViewBuilder
    private func configuration(_ shown: RunDraft) -> some View {
        Section {
            fold("Cách chạy", RunSummaryText.how(draft ?? shown), isOpen: $showsHow)
            if showsHow {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Picker("Chế độ", selection: binding(shown, \.mode)) {
                        ForEach(DesktopMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(draft?.mode.detail ?? "").font(.callout).foregroundStyle(Palette.secondaryText)
                    if draft?.mode == .rehearse {
                        Text("Diễn tập bỏ mọi quyền tệp và skill của đội.").font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                    if draft?.mode.needsTest == true {
                        LabeledContent("Tệp test") {
                            TextField("Tệp test", text: binding(shown, \.test), prompt: Text("ví dụ test/sum.test.js"))
                                .labelsHidden()
                                .monospaced()
                                .multilineTextAlignment(.trailing)
                        }
                        Text("Bộ test cố định cho cả run. Đường dẫn tương đối trong dự án.").font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            fold("Tùy chọn nâng cao", RunSummaryText.advanced(draft ?? shown), isOpen: $showsAdvanced, blocked: advancedBlocks)
                .onChange(of: advancedBlocks, initial: true) { _, blocked in if blocked { showsAdvanced = true } }
            if showsAdvanced {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    if workspace.session.supportsQuestions {
                        Toggle("Lead được hỏi lại trước khi lập kế hoạch", isOn: binding(shown, \.askQuestions))
                        Text("Lead có thể hỏi tối đa ba nhóm câu mỗi lần lập kế hoạch. Câu trả lời không duyệt kế hoạch.")
                            .font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                    if workspace.session.supportsLocalTools {
                        Toggle("Lead được xin tra cứu bằng công cụ cục bộ", isOn: binding(shown, \.localTools))
                            .disabled(draft?.mode == .rehearse && draft?.localTools != true)
                        Text(draft?.mode == .rehearse
                             ? "Diễn tập không chạy công cụ. Chọn chế độ khác để bật."
                             : "Khi lập kế hoạch, Lead có thể xin tối đa ba lần tra cứu chỉ đọc bằng công cụ bạn đã đăng ký trong tools.json của Core. Mỗi lần bạn cho phép hoặc từ chối riêng. App không cài hay chạy công cụ.")
                            .font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                    if workspace.session.supportsStructuralReplans {
                        Toggle("Lead được đề xuất đổi cấu trúc đồ thị giữa các đợt", isOn: binding(shown, \.structuralReplans))
                            .disabled(draft?.mode != .coordinate && draft?.structuralReplans != true)
                        Text(draft?.mode == .coordinate
                             ? "Bạn hoặc Lead có thể đề xuất tách, gộp hay thay tác vụ chưa xong, tối đa hai lần mỗi run. Core cho bạn xem trước; đồ thị chỉ đổi khi bạn chấp nhận. Quyền, reviewer và test không đổi. Chạy lại run cần bật lại."
                             : "Chỉ có ở chế độ Điều phối, khi run tương tác và có test.")
                            .font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                    if draft?.mode == .coordinate {
                        Toggle("Khôi phục thủ công (bạn chọn worker khi một tác vụ lỗi)", isOn: binding(shown, \.manualRecovery))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if showsAdvanced {
            if let memory = workspace.memory {
                NoteSelectionSection(memory: memory, selection: binding(shown, \.leadNotes), mode: draft?.mode ?? .rehearse)
            }
            if draft?.mode.needsTest == true {
                ExecutionPolicySection(policy: binding(shown, \.executionPolicy), mode: draft?.mode ?? .rehearse,
                                       providers: Runtime.allCases.filter { p in shown.team.contains { $0.role == .worker && $0.provider == p } },
                                       support: workspace.session.workerSupport, team: shown.team, workspace: workspace)
            }
        }
    }

    /// A plain button row, not a DisclosureGroup: the whole row answers, accessibility presses included.
    private func fold(_ title: String, _ detail: String, isOpen: Binding<Bool>, blocked: Bool = false) -> some View {
        Button { isOpen.wrappedValue.toggle() } label: {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).font(.callout).foregroundStyle(blocked ? Tone.error.text : Palette.secondaryText)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue("\(isOpen.wrappedValue ? "Đang mở" : "Đang đóng"), \(detail)")
    }

    /// The team Core receives, one line per agent. The grant editor opens under its own agent.
    @ViewBuilder
    private func roster(_ shown: RunDraft) -> some View {
        let mode = draft?.mode ?? shown.mode
        ForEach(Array(shown.team.enumerated()), id: \.offset) { index, agent in
            VStack(alignment: .leading, spacing: Metrics.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Text(agent.name).fontWeight(.medium)
                    Text("\(agent.role.title) · \(DiscoveryText.agentLine(agent))").foregroundStyle(Palette.secondaryText)
                    Spacer()
                    if mode != .rehearse, agent.role != .lead {
                        Button(editing == agent.name ? "Xong" : "Sửa quyền tệp") {
                            editing = editing == agent.name ? nil : agent.name
                        }
                        .buttonStyle(.link)
                        .accessibilityLabel(editing == agent.name ? "Đóng quyền tệp của \(agent.name)" : "Sửa quyền tệp của \(agent.name)")
                    }
                }
                if editing == agent.name, mode != .rehearse {
                    AgentGrantEditor(agent: agentBinding(index, shown: agent), mode: mode,
                                     workers: (draft?.team ?? []).filter { $0.role == .worker && $0.name != agent.name }.map(\.name))
                } else if let files = RunSummaryText.files(agent, mode: mode) {
                    Text(files).font(.callout).foregroundStyle(Palette.secondaryText).lineLimit(2).truncationMode(.middle)
                }
            }
        }
    }

    private func binding<Value>(_ shown: RunDraft, _ path: WritableKeyPath<RunDraft, Value>) -> Binding<Value> {
        Binding { (draft ?? shown)[keyPath: path] } set: { draft?[keyPath: path] = $0 }
    }

    private func agentBinding(_ index: Int, shown: CoreIPC.Agent) -> Binding<CoreIPC.Agent> {
        Binding {
            guard let team = draft?.team, team.indices.contains(index) else { return shown }
            return team[index]
        } set: { agent in
            if draft?.team.indices.contains(index) == true { draft?.team[index] = agent }
        }
    }
}

/// The grants one agent accepts in this mode. The sheet's row above it names the agent and its CLI.
struct AgentGrantEditor: View {
    @Binding var agent: CoreIPC.Agent
    let mode: DesktopMode
    let workers: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Quyền \(agent.permission.title) · skills: \((agent.skills ?? []).isEmpty ? "không" : agent.skills!.joined(separator: ", "))")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            if mode != .rehearse, agent.role == .worker && agent.permission == .edit && mode.allowsEdits {
                paths("Tệp chính", \.scope)
                list("Sửa thêm", \.editFiles)
                list("Tạo mới", \.createFiles)
                if mode.allowsSharedFiles { list("Dùng chung", \.sharedFiles) }
            }
            if mode != .rehearse, agent.role == .reviewer {
                LabeledContent("Phạm vi đọc") {
                    TextField("Phạm vi đọc", text: $agent.readScope, prompt: Text("không đọc nguồn"))
                        .labelsHidden()
                        .monospaced()
                        .multilineTextAlignment(.trailing)
                }
                Text("Một tệp hoặc thư mục của dự án, đọc như lúc run bắt đầu, ví dụ tệp test. Tối đa 32 tệp, 32 KiB. Để trống: \(agent.name) chỉ xem bằng chứng Core gửi.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if agent.role == .worker && mode == .coordinate && !workers.isEmpty {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Worker dự phòng được nhận đầu vào của \(agent.name)").font(.callout)
                    ForEach(workers, id: \.self) { name in
                        Toggle(name, isOn: Binding {
                            (agent.fallbackWorkers ?? []).contains(name)
                        } set: { isOn in
                            var names = agent.fallbackWorkers ?? []
                            if isOn { names.append(name) } else { names.removeAll { $0 == name } }
                            agent.fallbackWorkers = names.isEmpty ? nil : names
                        })
                        .toggleStyle(.checkbox)
                    }
                }
            }
        }
        .padding(.vertical, Metrics.xs)
    }

    private func paths(_ title: String, _ path: WritableKeyPath<CoreIPC.Agent, String?>) -> some View {
        LabeledContent(title) {
            TextField(title, text: Binding { agent[keyPath: path] ?? "" } set: { agent[keyPath: path] = $0.isEmpty ? nil : $0 })
                .labelsHidden()
                .monospaced()
                .multilineTextAlignment(.trailing)
        }
    }

    private func list(_ title: String, _ path: WritableKeyPath<CoreIPC.Agent, [String]?>) -> some View {
        LabeledContent(title) {
        TextField(title, text: Binding {
            (agent[keyPath: path] ?? []).joined(separator: ", ")
        } set: { text in
            let items = text.split(whereSeparator: { $0 == "," || $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            agent[keyPath: path] = items.isEmpty ? nil : items
        }, prompt: Text("đường dẫn, cách nhau bằng dấu phẩy"))
        .labelsHidden()
        .monospaced()
        .multilineTextAlignment(.trailing)
        }
    }
}

extension DesktopMode {
    var title: String {
        switch self {
        case .rehearse: "Diễn tập"
        case .live: "Live"
        case .develop: "Phát triển"
        case .coordinate: "Điều phối"
        }
    }

    var detail: String {
        switch self {
        case .rehearse: "Không gọi CLI nào, không tốn hạn mức. Không phải bằng chứng test."
        case .live: "Các agent trả lời bằng văn bản qua CLI. Không sửa tệp, không chạy test."
        case .develop: "Worker có quyền sửa đề xuất thay đổi; Core build và chạy bộ test cố định."
        case .coordinate: "Như Phát triển, có đồ thị phụ thuộc, tệp dùng chung và worker dự phòng."
        }
    }
}

extension CoreIPC.Role {
    var title: String {
        switch self {
        case .lead: "Lead"
        case .worker: "Worker"
        case .reviewer: "Reviewer"
        }
    }
}

extension CoreIPC.Permission {
    var title: String {
        switch self {
        case .prompt: "chỉ trả lời"
        case .read: "đọc"
        case .propose: "đề xuất"
        case .edit: "sửa"
        }
    }
}
