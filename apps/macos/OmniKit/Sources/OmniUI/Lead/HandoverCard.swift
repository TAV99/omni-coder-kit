import AppKit
import OmniCore
import SwiftUI

/// One card between the talk and the run: what to do, which team, which files and which test.
/// "Giao cho đội" saves and approves exactly this text, has Core review the team, then starts the Lead's plan.
/// Workers still wait for the person to approve that plan.
struct HandoverCard: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    let snapshot: CoreIPC.DiscoverySnapshot
    let canSendCommands: Bool
    var openRun: (Int64) -> Void = { _ in }
    /// The run is on screen above and still works or waits for a decision, so there is nothing to hand over.
    var isRunActive = false
    /// The run is on screen above, so the card needs no way to it.
    var showsRun = false
    /// Opens the team settings: with a name that team, without one a new team with this conversation's Lead.
    var openTeam: (CoreIPC.LeadRequirement, String?) -> Void = { _, _ in }

    @Environment(\.appearsActive) private var appearsActive
    @State private var form = HandoverForm()
    @State private var showsOptions = false

    enum Stage: Equatable {
        /// Talk stays talk: only an offer to write the work down.
        case invitation
        case card
        case handedOver(Int64)

        init(hasDesign: Bool, editing: Bool, run: Int64?) {
            self = if editing { .card } else if let run { .handedOver(run) } else { hasDesign ? .card : .invitation }
        }
    }

    private var issue: HandoverIssue? {
        guard form.isLoaded else { return nil }
        let order = form.order
        return .first(order: order, preset: form.team, teams: workspace.teams, lead: snapshot.leadRequirement,
                      catalogs: workspace.catalogs, hasTest: HandoverTeam.hasFile(order.test, in: workspace.canonicalProject),
                      activeRun: workspace.activeRun)
    }

    private var isIdle: Bool { session.canProposeOrEditDesign && canSendCommands && !session.isHandingOver }

    private var canHandOver: Bool {
        isIdle && form.isLoaded && issue == nil && workspace.client.workerSupport.isolatedDefault
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            if let outstanding = session.outstanding, outstanding.problem != nil, belongsHere(outstanding.payload) {
                DiscoveryOutstandingBar(session: session, outstanding: outstanding, canSendCommands: canSendCommands) {
                    await retry(outstanding.payload)
                }
            }
            switch Stage(hasDesign: snapshot.design != nil, editing: form.isEditing, run: snapshot.runId) {
            // With the choice in the message box, chat stays free of offers to hand work over.
            case .invitation: if !session.offersDestination || session.destination == .team { invitation }
            case .card: card
            case .handedOver(let run): if !isRunActive { handedOver(run) }
            }
        }
        .onAppear { if !form.isEditing { form.showDesign(snapshot.design) } }
        .onChange(of: snapshot.design?.digest) { _, _ in
            form.showDesign(snapshot.design)
            if session.offersDestination, !session.isHandingOver { form.adoptPicked(project: workspace.canonicalProject) }
        }
        .onChange(of: snapshot.leadRequirement) { _, lead in form.follow(lead) }
        .onChange(of: snapshot.assembly?.digest) { _, _ in form.showAssembly(snapshot.assembly) }
        .task(id: workspace.teams) { await form.load(workspace, snapshot: snapshot) }
        // Teams are edited in the settings window. Coming back reads the saved ones again.
        .onChange(of: appearsActive) { _, active in
            guard active, snapshot.runId == nil, !session.isHandingOver else { return }
            Task { await form.load(workspace, snapshot: snapshot) }
        }
    }

    // MARK: Before and after

    private var invitation: some View {
        HStack(spacing: Metrics.md) {
            Button(session.offersDestination ? "Soạn từ cuộc trò chuyện" : "Soạn bản giao việc") { Task { _ = await session.proposeDesign() } }
                .disabled(!isIdle)
                .help("Lead tổng hợp cuộc trò chuyện thành bản giao việc để bạn xem. Chạy 1 lượt gọi CLI Lead.")
            Button("Tự viết…") { form.isEditing = true }
                .buttonStyle(.link)
                .disabled(!isIdle)
        }
    }

    private func handedOver(_ run: Int64) -> some View {
        HStack(spacing: Metrics.md) {
            if !showsRun { openButton(run) }
            Button("Sửa và giao lại…") { form.isEditing = true }
                .buttonStyle(.link)
                .disabled(!isIdle)
                .help("Sửa nội dung hoặc đổi đội, rồi tạo một run mới. Run cũ giữ nguyên.")
        }
    }

    private func openButton(_ run: Int64) -> some View {
        Button("Mở run #\(run)") {
            Task {
                await workspace.open(run: run)
                openRun(run)
            }
        }
    }

    // MARK: The card

    private var card: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            HStack(alignment: .firstTextBaseline) {
                Text("Bản giao việc").font(.headline)
                Spacer()
                if form.isEditing {
                    Button("Hủy") {
                        form.isEditing = false
                        form.design = snapshot.design.map(CoreIPC.DesignProposal.init(from:)) ?? .init()
                    }
                    Button("Lưu") { Task { if await session.editDesign(form.design) { form.isEditing = false } } }
                        .disabled(!isIdle || !form.design.isNonBlank || form.design.matches(snapshot.design))
                        .help("Lưu tại Core, không gọi CLI.")
                } else {
                    Button("Sửa") { form.isEditing = true }.disabled(!isIdle)
                }
            }
            if form.isEditing { fields } else { text }
            Divider()
            teamRows
            testRow
            if AutonomyPicker.isShown(form.autonomy, support: workspace.client.workerSupport) {
                // Core never lets a run from a conversation change its graph.
                AutonomyPicker(autonomy: $form.autonomy, support: workspace.client.workerSupport, replans: false,
                               project: workspace.canonicalProject, isInCard: true)
                    .fixedSize(horizontal: false, vertical: true)
            }
            FoldRow(title: "Tùy chọn nâng cao", detail: optionsSummary, isOpen: $showsOptions)
            if showsOptions {
                HandoverOptions(workspace: workspace, session: session, snapshot: snapshot, form: form, isIdle: isIdle)
                    .padding(.leading, Metrics.contentPadding / 2)
            }
            Divider()
            footer
        }
        .disabled(session.isHandingOver)
        .chatCard("Bản giao việc")
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            part("Mục tiêu", form.design.goal)
            part("Cách làm", form.design.approach)
            part("Xong khi", form.design.acceptance)
        }
    }

    private func part(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout).foregroundStyle(Palette.secondaryText)
            Text(value).textSelection(.enabled)
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            field("Mục tiêu", "Kết quả cần có", $form.design.goal, 2...5)
            field("Cách làm", "Phạm vi, cấu trúc và ràng buộc", $form.design.approach, 3...8)
            field("Xong khi", "Điều kiện kiểm được", $form.design.acceptance, 2...6)
            Text("Worker chỉ nhận ba mục này, không nhận cuộc trò chuyện.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
        }
    }

    private func field(_ title: String, _ prompt: String, _ value: Binding<String>, _ lines: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout).foregroundStyle(Palette.secondaryText)
            TextField(title, text: value, prompt: Text(prompt), axis: .vertical)
                .labelsHidden()
                .lineLimit(lines)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var teamRows: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.sm) {
                Text("Đội").font(.callout).foregroundStyle(Palette.secondaryText)
                Menu {
                    ForEach(workspace.teams.filter { form.teams[$0] != nil }, id: \.self) { name in
                        Button(name) {
                            form.choose(name)
                            if session.offersDestination {
                                let lead = ChatDefaults.load(project: workspace.canonicalProject)?.lead ?? snapshot.leadRequirement
                                ChatDefaults(lead: lead, team: name).save(project: workspace.canonicalProject)
                            }
                            Task { await form.readCatalogs(workspace) }
                        }
                    }
                    Divider()
                    if !form.preset.isEmpty {
                        Button("Sửa đội “\(form.preset)”…") { openTeam(snapshot.leadRequirement, form.preset) }
                    }
                    Button("Tạo đội mới…") { openTeam(snapshot.leadRequirement, nil) }
                } label: {
                    Text(form.preset.isEmpty ? "Chọn đội" : form.preset).lineLimit(1)
                }
                .fixedSize()
                .accessibilityLabel("Đội: \(form.preset.isEmpty ? "chưa chọn" : form.preset)")
                .help(form.teamLead == nil
                    ? "Chỉ liệt kê đội do \(DiscoveryText.leadLine(snapshot.leadRequirement)) làm Lead, như cuộc trò chuyện này."
                    : "Đội nhận việc này. Đội đã lưu không đổi.")
            }
            if form.teamLead != nil, let own = ChatDefaults.lead(of: form.savedTeam) { leadRow(own) }
            ForEach(form.team.filter { $0.role != .lead }, id: \.name) { member in
                // With one worker there is nothing to choose. A worker left out stays in sight.
                if member.role == .worker, form.teamWorkers.count > 1 {
                    Toggle(isOn: Binding { form.workers.contains(member.name) } set: { on in
                        if on { form.workers.insert(member.name) } else { form.workers.remove(member.name) }
                    }) { memberRow(member) }
                        .toggleStyle(.checkbox)
                } else {
                    memberRow(member)
                }
            }
        }
    }

    /// The Lead of this hand-over: the CLI that already knows the conversation, or the team's own.
    @ViewBuilder
    private func leadRow(_ own: CoreIPC.LeadRequirement) -> some View {
        let here = snapshot.leadRequirement
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Metrics.sm) {
                Text("Lead").bold()
                if own == here {
                    Text(DiscoveryText.leadLine(own)).foregroundStyle(Palette.secondaryText)
                } else {
                    Menu {
                        Picker("Lead", selection: $form.teamLead) {
                            Text("\(DiscoveryText.leadLine(here)) · đang trò chuyện").tag(CoreIPC.TeamLead?.some(.conversation))
                            Text("\(DiscoveryText.leadLine(own)) · Lead của đội").tag(CoreIPC.TeamLead?.some(.preset))
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Text(DiscoveryText.leadLine(form.teamLead == .preset ? own : here)).lineLimit(1)
                    }
                    .fixedSize()
                    .help("Chỉ đổi cho lần giao này.")
                }
            }
            if let shared = HandoverTeam.sharedCLI(form.team) {
                Text(shared).font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }

    private func memberRow(_ member: CoreIPC.Agent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(Text(member.name).bold())  \(Text(DiscoveryText.agentLine(member)).foregroundStyle(Palette.secondaryText))")
            Text(member.role == .reviewer ? "Kiểm lại kết quả" : DesignReviewText.grantsSummary(for: member))
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
            if let instructions = member.instructions, !instructions.isEmpty {
                Text("Chỉ dẫn: \(instructions)")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(2)
                    .help(instructions)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var testRow: some View {
        HStack(spacing: Metrics.sm) {
            Text("Test").font(.callout).foregroundStyle(Palette.secondaryText)
            TextField("Tệp test", text: $form.test, prompt: Text("ví dụ test/sum.test.js"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
            Button("Chọn…", action: chooseTest)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if !workspace.client.workerSupport.isolatedDefault {
                Label("Cập nhật Core để giao việc cho đội.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Tone.attention.text)
            } else if let issue {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                    Label(issue.text, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.attention.text)
                    fixButton(issue.fix)
                }
            }
            HStack(spacing: Metrics.md) {
                Button(session.isHandingOver ? "Đang giao việc…" : "Giao cho đội", action: handOver)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canHandOver)
                if session.isHandingOver { ProgressView().controlSize(.small) }
                Text("Lead lập kế hoạch trước. Chưa có tệp nào được sửa cho đến khi bạn duyệt kế hoạch.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
        }
    }

    @ViewBuilder
    private func fixButton(_ fix: HandoverIssue.Fix) -> some View {
        switch fix {
        case .createTeam: Button("Tạo đội…") { openTeam(snapshot.leadRequirement, nil) }
        case .editTeam: Button("Sửa đội…") { openTeam(snapshot.leadRequirement, form.preset) }
        case .editText: if !form.isEditing { Button("Sửa") { form.isEditing = true } }
        case .openRun(let run): openButton(run)
        case .chooseTest, .chooseWorkers: EmptyView() // Their controls are right above.
        }
    }

    private var optionsSummary: String {
        var parts = [form.executionPolicy == nil ? "Lịch mặc định" : "Lịch tự đặt"]
        if form.workerQuestions { parts.append("worker được hỏi lại") }
        return parts.joined(separator: " · ")
    }

    // MARK: Actions

    private func handOver() {
        let order = form.order
        // The card only shows for work with a run after "Sửa và giao lại".
        let again = snapshot.runId != nil
        Task {
            if await workspace.handOver(order, again: again) != nil {
                form.isEditing = false
            } else {
                // The refusal may be about a team saved elsewhere: show the current one.
                await form.load(workspace, snapshot: session.snapshot ?? snapshot)
            }
        }
    }

    private func retry(_ payload: DiscoveryOutstanding.Payload) async {
        guard case .designStartPlan = payload else { _ = await session.retryOutstanding(); return }
        _ = await workspace.retryDiscoveryStartPlan()
    }

    private func belongsHere(_ payload: DiscoveryOutstanding.Payload) -> Bool {
        switch payload {
        case .designPropose, .designEdit, .designDecide, .teamPropose, .teamRoute, .designStartPlan: true
        default: false
        }
    }

    private func chooseTest() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(filePath: workspace.canonicalProject)
        panel.prompt = "Chọn"
        panel.message = "Chọn tệp test trong dự án."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            if let path = HandoverTeam.relative(url, to: workspace.canonicalProject) {
                form.test = path
            } else {
                session.problem = "Tệp test phải nằm trong thư mục dự án."
            }
        }
    }
}
