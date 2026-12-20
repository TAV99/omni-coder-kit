import OmniCore
import SwiftUI

/// Pre-run conversation with one CLI Lead before selecting a team, preset or test (Lead P2).
/// Opening, listing and reading spend zero CLI calls; sending text or answers runs one CLI Lead turn.
struct DiscoveryView: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    let canSendCommands: Bool
    var newRun: () -> Void = {}
    var openRun: (Int64) -> Void = { _ in }
    var openTeam: (CoreIPC.LeadRequirement, String?) -> Void = { _, _ in }
    @State private var visibleHeight: CGFloat = 0
    @State private var renamePopoverDraft: ThreadRenameDraft?
    @State private var forkPopoverDraft: ThreadForkDraft?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            // Where this conversation sits in Think → Plan → Cook → Check → Review → Ship.
            StageLine(office: session.snapshot.map(OfficeStage.discovery) ?? .think)
                .padding(.horizontal, Metrics.lg)
                .padding(.vertical, Metrics.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if let problem = session.problem {
                problemBanner(problem)
                Divider()
            }
            if let snapshot = session.snapshot {
                transcript(snapshot)
            } else {
                startPane
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if session.snapshot != nil {
                DiscoveryComposer(session: session, canSendCommands: canSendCommands)
            }
        }
        .task(id: workspace.canonicalProject) {
            await session.loadThreads(reset: true)
            if session.threadID == nil, let latest = session.threads.first {
                await session.selectThread(latest.thread)
            }
        }
    }

    private var headerBar: some View {
        let snapshot = session.snapshot
        let threadActions: DiscoveryHeader.ThreadActions? = snapshot.flatMap { snapshot in
            guard session.supportsThreadLibrary else { return nil }
            let isArchived = snapshot.archived == true
            let blocked = !canSendCommands || snapshot.pending
            return DiscoveryHeader.ThreadActions(
                canEdit: !blocked && !session.isReadOnly,
                isArchived: isArchived,
                canArchive: !blocked && (isArchived || !snapshot.hasActiveLinkedRun),
                archiveHelp: !isArchived && snapshot.hasActiveLinkedRun
                    ? "Không thể lưu trữ khi hội thoại còn run đang hoạt động."
                    : isArchived ? "Khôi phục hội thoại để tiếp tục trao đổi." : "Lưu trữ hội thoại (giữ lại toàn bộ lịch sử cục bộ)."
            )
        }
        return DiscoveryHeader(
            projectName: workspace.projectName,
            projectPath: workspace.canonicalProject,
            threads: session.threads,
            currentTitle: snapshot.map { $0.title ?? "Hội thoại #\($0.thread)" }
                ?? session.threadID.map { "Hội thoại #\($0)" },
            threadActions: threadActions,
            canSendCommands: canSendCommands,
            canOpenThread: canSendCommands && !session.isOpening && session.supportsDiscovery,
            renameDraft: $renamePopoverDraft,
            forkDraft: $forkPopoverDraft,
            changeProject: {
                ProjectWindow.choose { url in
                    Task { await workspace.open(project: url) }
                }
            },
            selectThread: { thread in Task { await session.selectThread(thread) } },
            startRename: {
                guard let snapshot = session.snapshot else { return }
                renamePopoverDraft = ThreadRenameDraft(initialTitle: snapshot.title ?? "")
            },
            startFork: {
                guard let snapshot = session.snapshot else { return }
                let suggested = (snapshot.title ?? "Hội thoại #\(snapshot.thread)") + " (nhánh)"
                forkPopoverDraft = ThreadForkDraft(atVersion: snapshot.version, initialTitle: suggested)
            },
            rename: { title in
                renamePopoverDraft = nil
                Task { _ = await session.renameThread(title: title) }
            },
            fork: { atVersion, title in
                forkPopoverDraft = nil
                Task { _ = await session.forkThread(atVersion: atVersion, title: title, switchToChild: true) }
            },
            toggleArchive: {
                let archive = session.snapshot?.archived != true
                Task { _ = await session.archiveThread(archive) }
            },
            openThread: { Task { _ = await session.openThread() } },
            newRun: newRun
        )
    }

    private func problemBanner(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Label(text, systemImage: "exclamationmark.triangle")
                .foregroundStyle(Tone.error.text)
                .font(.callout)
            Spacer()
            Button("Làm mới") { Task { _ = await session.refresh() } }
                .font(.callout)
            Button("Đóng") { session.problem = nil }
                .font(.callout)
        }
        .padding(.horizontal, Metrics.contentPadding)
        .padding(.vertical, Metrics.sm)
        .background(Tone.error.mark.opacity(0.08))
    }

    private var providerPicker: some View {
        Picker("Nhà cung cấp CLI", selection: $session.selectedProvider) {
            ForEach(Runtime.allCases, id: \.self) { runtime in
                Text(DiscoveryText.provider(runtime)).tag(runtime)
            }
        }
        .labelsHidden()
        .accessibilityLabel("Chọn CLI Lead")
    }

    private var startPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.inspectorBlock) {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    Text("Trao đổi mục tiêu với AI Lead").font(.title2).bold()
                    Text("Làm rõ yêu cầu, phạm vi và tiêu chí nghiệm thu với một CLI Lead trước khi chọn đội, preset hay bộ test.")
                        .foregroundStyle(Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                GroupBox("Chọn CLI Lead") {
                    VStack(alignment: .leading, spacing: Metrics.md) {
                        // AppKit's segmented control cannot shrink below its labels, and the split view
                        // grows the window to fit it. The group title names the choice, so the picker
                        // drops its own label and turns into a menu when even the segments do not fit.
                        ViewThatFits(in: .horizontal) {
                            providerPicker.pickerStyle(.segmented).fixedSize()
                            providerPicker.pickerStyle(.menu)
                        }

                        if workspace.client.supportsModelCatalog {
                            // The pickers' own sizes must not reach the split view, or it narrows the sidebar.
                            VStack(alignment: .leading, spacing: Metrics.sm) {
                                CatalogModelPicker(
                                    title: "Model", runtime: session.selectedProvider,
                                    model: Binding { session.selectedModel.isEmpty ? nil : session.selectedModel }
                                        set: { session.selectedModel = $0 ?? "" },
                                    effort: Binding { session.selectedEffort.isEmpty ? nil : session.selectedEffort }
                                        set: { session.selectedEffort = $0 ?? "" },
                                    workspace: workspace)
                            }
                            .frame(minWidth: 0, idealWidth: 320, maxWidth: .infinity, alignment: .leading)
                            .onChange(of: session.selectedProvider) { _, _ in
                                session.selectedModel = ""
                                session.selectedEffort = ""
                            }
                        } else {
                            TextField("Model (để trống để dùng mặc định của CLI)", text: $session.selectedModel)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Tên model tùy chọn cho CLI Lead")
                        }

                        Text("Mở hội thoại là thao tác cục bộ, không gọi CLI và không tạo run. Chỉ khi bạn gửi tin nhắn hoặc trả lời câu hỏi mới chạy 1 lượt gọi CLI.")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack {
                            Button(session.isOpening ? "Đang mở…" : "Bắt đầu hội thoại") {
                                Task { _ = await session.openThread() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSendCommands || session.isOpening || !session.supportsDiscovery)
                            Spacer()
                            Button("Tạo run trực tiếp…", action: newRun)
                                .disabled(!canSendCommands)
                        }
                    }
                    .padding(Metrics.sm)
                }

                if !session.threads.isEmpty {
                    GroupBox("Hội thoại gần đây của \(workspace.projectName)") {
                        VStack(alignment: .leading, spacing: Metrics.sm) {
                            ForEach(session.threads) { item in
                                Button {
                                    Task { await session.selectThread(item.thread) }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title ?? "Hội thoại #\(item.thread)").bold()
                                            Text("\(DiscoveryText.leadLine(item.leadRequirement)) · v\(item.version)")
                                                .font(.callout)
                                                .foregroundStyle(Palette.secondaryText)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .foregroundStyle(Palette.secondaryText)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if item.thread != session.threads.last?.thread { Divider() }
                            }
                        }
                        .padding(Metrics.sm)
                    }
                }
            }
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.vertical, Metrics.xl)
            .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func transcript(_ snapshot: CoreIPC.DiscoverySnapshot) -> some View {
        let leadName = DiscoveryText.provider(snapshot.provider)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Metrics.lg) {
                    if let origin = snapshot.threadOrigin {
                        HStack(spacing: Metrics.sm) {
                            Label("Tách từ hội thoại #\(origin.thread) tại v\(origin.version) · nhánh mới không kế thừa quyền duyệt hay run cũ.",
                                  systemImage: "arrow.triangle.branch")
                                .font(.callout)
                                .foregroundStyle(Palette.secondaryText)
                            Button("Mở hội thoại gốc") {
                                Task { await session.selectThread(origin.thread) }
                            }
                            .buttonStyle(.link)
                            .font(.callout)
                        }
                    }

                    if session.hasOlder {
                        Button(session.isLoadingOlder ? "Đang tải…" : "Tải lượt cũ hơn") {
                            let anchor = session.entries.first?.version
                            Task {
                                if await session.loadOlder(), let anchor {
                                    proxy.scrollTo(anchor, anchor: .top)
                                }
                            }
                        }
                        .disabled(session.isLoadingOlder)
                        .id("older")
                    }

                    if session.entries.isEmpty {
                        VStack(alignment: .leading, spacing: Metrics.xs) {
                            Text("Hội thoại #\(snapshot.thread) · \(leadName)").bold()
                            Text("Nhập mục tiêu ở ô bên dưới để bắt đầu trao đổi. Không có đội hay worker nào chạy ở bước này.")
                                .foregroundStyle(Palette.secondaryText)
                        }
                        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
                    }

                    ForEach(session.entries) { entry in
                        let previousQuestions = questionsBefore(entry.version)
                        DiscoveryEntryRow(
                            entry: entry,
                            leadName: leadName,
                            previousQuestions: previousQuestions,
                            isLatestActiveQuestions: entry.version == snapshot.version && session.activeQuestions != nil
                        )
                        .id(entry.version)
                    }

                    if let questions = session.activeQuestions {
                        DiscoveryQuestionGroupView(
                            session: session,
                            questions: questions,
                            lead: leadName,
                            canSendCommands: canSendCommands
                        )
                        .id("active-questions")
                    }

                    if workspace.supportsDesignReview && snapshot.hasChat && !snapshot.hasPendingQuestions {
                        DesignReviewView(
                            session: session,
                            snapshot: snapshot,
                            canSendCommands: canSendCommands
                        )
                        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
                        .id("design-review")
                    }

                    if workspace.supportsTeamAssembly && (snapshot.approved || snapshot.assembly != nil || snapshot.runId != nil) {
                        TeamReviewView(
                            workspace: workspace,
                            session: session,
                            snapshot: snapshot,
                            canSendCommands: canSendCommands,
                            onRunStarted: openRun,
                            openTeam: openTeam
                        )
                        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
                        .id("team-review")
                    }
                }
                .padding(.horizontal, Metrics.contentPadding)
                .padding(.vertical, Metrics.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: visibleHeight, alignment: .bottom)
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { visibleHeight = $0 }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.top, for: .alignment)
            .onChange(of: session.entries.last?.version) { _, last in
                if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
            }
        }
    }

    private func questionsBefore(_ version: Int64) -> [CoreIPC.Question] {
        session.entries.last(where: { $0.version < version && $0.questions != nil })?.questions ?? []
    }
}

/// One versioned discovery step: user input, localized settlement state, untrusted Lead reply or safe failure.
struct DiscoveryEntryRow: View {
    let entry: CoreIPC.DiscoveryEntry
    let leadName: String
    let previousQuestions: [CoreIPC.Question]
    let isLatestActiveQuestions: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Text(actorLabel).bold())  \(Text("v\(entry.version)").monospaced().foregroundStyle(Palette.secondaryText))  \(Text(entry.at, format: .dateTime.hour().minute()).foregroundStyle(Palette.secondaryText))")
                Spacer()
                Label(DiscoveryText.state(entry.state), systemImage: stateSymbol)
                    .foregroundStyle(stateTone.text)
                    .font(.callout)
            }

            if let text = entry.inputText {
                Text(text).textSelection(.enabled)
            } else if let answers = entry.inputAnswers {
                DiscoveryAnswerSummaryView(answers: answers, previousQuestions: previousQuestions)
            } else if entry.op == "design_decide", let decision = entry.designDecision {
                Text("\(DesignReviewText.decision(decision))\(entry.stepDigest.map { " · \(String($0.prefix(10)))" } ?? "")")
                    .font(.callout)
            } else if entry.op == "team_propose" || entry.op == "team_route" {
                let workersDesc = entry.selectedWorkers.map { $0.joined(separator: ", ") } ?? "Lead gợi ý"
                Text("Preset \(entry.presetName ?? "—") · \(workersDesc)")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            } else if entry.op == "design_start_plan", let runID = entry.runId {
                Text("Đã tạo và gắn Run #\(runID) để Lead lập kế hoạch.")
                    .font(.callout)
                    .foregroundStyle(Tone.evidence.text)
            }

            // The composer bar owns "Hủy lượt": it stays on screen while this row can scroll away.
            if entry.isPending {
                HStack(spacing: Metrics.md) {
                    ProgressView().controlSize(.small)
                    Text("Đang chờ \(leadName) phản hồi…")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
                .padding(.leading, Metrics.lg)
            } else if entry.state == "done", let reply = entry.reply {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("\(leadName) · văn bản từ CLI, chỉ để tham khảo")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Text(reply).textSelection(.enabled)
                    if let asked = entry.questions, !asked.isEmpty, !isLatestActiveQuestions {
                        ForEach(asked) { QuestionSummary(question: $0) }
                    }
                }
                .padding(.leading, Metrics.lg)
            } else if entry.state == "done", let design = entry.designOutput {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("\(entry.op == "design_edit" ? "Bản sửa thiết kế cục bộ" : "\(leadName) đề xuất thiết kế") · \(String(design.digest.prefix(10)))")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Text(design.goal).bold().textSelection(.enabled)
                    Text(design.approach).font(.callout).textSelection(.enabled)
                }
                .padding(.leading, Metrics.lg)
            } else if entry.state == "done", let assembly = entry.assemblyOutput {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Bản xem trước đội · \(assembly.preset) · \(String(assembly.digest.prefix(10)))")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Text(assembly.reason).font(.callout).textSelection(.enabled)
                }
                .padding(.leading, Metrics.lg)
            } else if entry.state == "failed" {
                Label(DiscoveryText.failure(entry.failureReason), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(Tone.error.text)
                    .padding(.leading, Metrics.lg)
            } else if entry.state == "interrupted" {
                Text("Lượt này bị ngắt khi Core dừng và không tự chạy lại. Bạn có thể gửi lại một lượt mới khi sẵn sàng.")
                    .font(.callout)
                    .foregroundStyle(Tone.attention.text)
                    .padding(.leading, Metrics.lg)
            } else if entry.state == "cancelled" {
                Text("Lượt đã được hủy theo yêu cầu của bạn.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.leading, Metrics.lg)
            } else if entry.isUnknownState {
                Label("Trạng thái “\(entry.state)” chưa được phiên bản này nhận diện. Hội thoại được giữ ở chế độ chỉ đọc.",
                      systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.leading, Metrics.lg)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var actorLabel: String {
        switch entry.op {
        case "design_propose": "Đề xuất thiết kế"
        case "design_edit": "Chỉnh sửa thiết kế"
        case "design_decide": "Quyết định thiết kế"
        case "team_propose": "Xem trước đội"
        case "team_route": "Định tuyến đội"
        case "design_start_plan": "Yêu cầu lập kế hoạch"
        default: entry.inputAnswers != nil ? "Bạn đã trả lời" : "Bạn"
        }
    }

    private var stateSymbol: String {
        switch entry.state {
        case "pending": "ellipsis.bubble"
        case "done": "checkmark.bubble"
        case "cancelled": "xmark.circle"
        case "failed": "exclamationmark.bubble"
        case "interrupted": "bolt.slash.circle"
        default: "lock"
        }
    }

    private var stateTone: Tone {
        switch entry.state {
        case "pending": .active
        case "done": .evidence
        case "failed": .error
        case "interrupted": .attention
        default: .neutral
        }
    }
}

/// Inspector column for pre-run Discovery: thread facts, privacy/quota notice, and P3 readiness gate.
struct DiscoveryInspector: View {
    let workspace: WorkspaceModel
    let session: DiscoverySession
    var openRun: (Int64) -> Void = { _ in }

    var body: some View {
        InspectorPane(
            title: "Trao đổi với Lead",
            subtitle: session.snapshot.map { "Hội thoại #\($0.thread) · v\($0.version)" } ?? workspace.projectName
        ) {
            if let snapshot = session.snapshot {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Phiên hiện tại").bold()
                    Text("Dự án: \(workspace.projectName)").font(.callout)
                    Text("CLI Lead: \(DiscoveryText.leadLine(snapshot.leadRequirement))")
                        .font(.callout)
                    Text("Phiên bản máy chủ: v\(snapshot.version)")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    if snapshot.pending {
                        Label("Đang có 1 lượt CLI chạy", systemImage: "ellipsis.bubble")
                            .font(.callout)
                            .foregroundStyle(Tone.active.text)
                    } else if snapshot.hasPendingQuestions {
                        Label("Đang chờ bạn trả lời câu hỏi", systemImage: "questionmark.bubble")
                            .font(.callout)
                            .foregroundStyle(Tone.attention.text)
                    } else if session.isReadOnly {
                        Label("Chế độ chỉ đọc", systemImage: "lock")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                    } else if snapshot.hasChat {
                        Label("Đã ổn định", systemImage: "checkmark.circle")
                            .font(.callout)
                            .foregroundStyle(Tone.evidence.text)
                    }
                    if let runs = snapshot.runs, !runs.isEmpty {
                        VStack(alignment: .leading, spacing: Metrics.xs) {
                            Text("Các run gắn với hội thoại (\(runs.count))").bold()
                            ForEach(runs) { linked in
                                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("#\(linked.id) · \(RunStatus(linked.status).title)\(linked.parent.map { " · từ #\($0)" } ?? "")")
                                            .font(.callout.bold())
                                        Text(linked.goalExcerpt)
                                            .font(.caption)
                                            .foregroundStyle(Palette.secondaryText)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                    Button("Mở") {
                                        Task {
                                            await workspace.open(run: linked.id)
                                            openRun(linked.id)
                                        }
                                    }
                                    .font(.callout)
                                }
                            }
                        }
                    }

                    if session.supportsThreadLibrary {
                        VStack(alignment: .leading, spacing: Metrics.xs) {
                            HStack {
                                Text("Dòng thời gian hội thoại").bold()
                                Spacer()
                                Button(session.isLoadingTimeline ? "Đang tải…" : (session.timeline?.hasMore == true ? "Trang tiếp" : "Làm mới")) {
                                    Task { _ = await session.loadTimelinePage() }
                                }
                                .font(.callout)
                                .disabled(session.isLoadingTimeline)
                            }
                            if let items = session.timeline?.items, !items.isEmpty {
                                Text("Đã tải \(items.count) mốc (con trỏ tới #\(session.timeline?.tailCursor ?? 0)).")
                                    .font(.caption)
                                    .foregroundStyle(Palette.secondaryText)
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Phạm vi và quyền riêng tư").bold()
                Text("Chỉ một CLI Lead tham gia. Chưa có preset, worker, quyền ghi tệp hay run nào được tạo. Tin nhắn chỉ nằm trong cơ sở dữ liệu cục bộ của Core và không ghi vào Nhật ký hoạt động.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }

            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Thiết kế & đội (P3)").bold()
                if let runID = session.snapshot?.runId {
                    Label("Đã gắn Run #\(runID)", systemImage: "link.circle.fill")
                        .font(.callout)
                        .foregroundStyle(Tone.evidence.text)
                    Button("Mở Run #\(runID)") {
                        Task {
                            await workspace.open(run: runID)
                            openRun(runID)
                        }
                    }
                } else if let assembly = session.snapshot?.assembly {
                    Label("Đã có bản xem trước đội (\(String(assembly.digest.prefix(10))))", systemImage: "person.3.fill")
                        .font(.callout)
                        .foregroundStyle(Tone.evidence.text)
                    Text("Preset: \(assembly.preset) · Test: \(assembly.test)")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                } else if session.snapshot?.approved == true {
                    Label("Thiết kế đã duyệt · sẵn sàng chọn đội", systemImage: "checkmark.seal.fill")
                        .font(.callout)
                        .foregroundStyle(Tone.evidence.text)
                } else if let design = session.snapshot?.design {
                    Label("Có bản thiết kế chờ duyệt (\(String(design.digest.prefix(10))))", systemImage: "doc.badge.clock")
                        .font(.callout)
                        .foregroundStyle(Tone.attention.text)
                } else if let handoff = session.handoffForP3 {
                    Text("Sẵn sàng rà soát thiết kế tại v\(handoff.version). Dùng thẻ Rà soát thiết kế chung trong khung hội thoại.")
                        .font(.callout)
                        .foregroundStyle(Tone.evidence.text)
                } else {
                    Text(p3BlockedReason)
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
        }
    }

    private var p3BlockedReason: String {
        guard let snapshot = session.snapshot else {
            return "Mở hội thoại và trao đổi ít nhất một lượt hoàn tất trước khi chuyển sang bước thiết kế."
        }
        if session.outstanding != nil {
            return "Còn yêu cầu chưa rõ biên nhận. Xác nhận hoặc bỏ yêu cầu đó trước."
        }
        if snapshot.pending {
            return "Đang chờ lượt Lead hoàn tất."
        }
        if snapshot.hasPendingQuestions {
            return "Trả lời hết câu hỏi hiện tại trước khi đề xuất thiết kế."
        }
        if session.isReadOnly {
            return "Hội thoại đang ở chế độ chỉ đọc."
        }
        if !snapshot.hasChat {
            return "Cần ít nhất một lượt trao đổi hoàn tất với Lead."
        }
        return "Hội thoại chưa sẵn sàng."
    }
}

/// Discovery toolbar: project, thread picker and thread actions. In a narrow detail column the
/// actions fold into one menu, so the header never needs more width than the column has.
struct DiscoveryHeader: View {
    struct ThreadActions {
        var canEdit: Bool
        var isArchived: Bool
        var canArchive: Bool
        var archiveHelp: String
    }

    let projectName: String
    let projectPath: String
    let threads: [CoreIPC.DiscoveryThreadSummary]
    let currentTitle: String?
    let threadActions: ThreadActions?
    let canSendCommands: Bool
    let canOpenThread: Bool
    @Binding var renameDraft: ThreadRenameDraft?
    @Binding var forkDraft: ThreadForkDraft?
    var changeProject: () -> Void = {}
    var selectThread: (Int64) -> Void = { _ in }
    var startRename: () -> Void = {}
    var startFork: () -> Void = {}
    var rename: (String) -> Void = { _ in }
    var fork: (Int64, String) -> Void = { _, _ in }
    var toggleArchive: () -> Void = {}
    var openThread: () -> Void = {}
    var newRun: () -> Void = {}

    private static let changeProjectTitle = "Đổi dự án…"
    private static let newThreadTitle = "Hội thoại mới"
    private static let newThreadHelp = "Mở hội thoại mới với CLI Lead đã chọn. Không gọi CLI cho tới khi bạn gửi tin."
    private static let newRunTitle = "Run mới…"
    private static let newRunHelp = "Tạo run trực tiếp với preset đã lưu (⇧⌘N)."

    var body: some View {
        HStack(spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(projectName).font(.headline).lineLimit(1)
                Text(projectPath)
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 48, alignment: .leading)
            .help(projectPath)

            // Widest layout that fits: every action as a button, then a menu beside "Run mới…", then the
            // menu alone. Only the last one lets the thread title shrink, so the header never needs more
            // width than the detail column has.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Metrics.md) {
                    threadMenu.fixedSize()
                    Spacer(minLength: Metrics.md)
                    Button(Self.changeProjectTitle, action: changeProject)
                        .disabled(!canSendCommands)
                    if let actions = threadActions {
                        Button("Đổi tên", action: startRename).disabled(!actions.canEdit)
                        Button("Tách nhánh", action: startFork).disabled(!actions.canEdit)
                        Button(actions.isArchived ? "Khôi phục" : "Lưu trữ", action: toggleArchive)
                            .disabled(!actions.canArchive)
                            .help(actions.archiveHelp)
                    }
                    newThreadButton.fixedSize()
                    newRunButton.fixedSize()
                }
                HStack(spacing: Metrics.md) {
                    threadMenu.fixedSize()
                    Spacer(minLength: Metrics.md)
                    moreMenu(includesNewRun: false).fixedSize()
                    newRunButton.fixedSize()
                }
                HStack(spacing: Metrics.md) {
                    threadMenu
                    Spacer(minLength: 0)
                    moreMenu(includesNewRun: true).fixedSize()
                }
            }
            // Both popovers point at the thread menu, which leads every layout.
            .background(alignment: .leading) {
                Color.clear.frame(width: 1).popover(item: $renameDraft, arrowEdge: .bottom) { draft in
                    ThreadRenamePopover(initialTitle: draft.initialTitle, dismiss: { renameDraft = nil }, onSubmit: rename)
                }
            }
            .overlay(alignment: .leading) {
                Color.clear.frame(width: 1).allowsHitTesting(false).popover(item: $forkDraft, arrowEdge: .bottom) { draft in
                    ThreadForkPopover(atVersion: draft.atVersion, initialTitle: draft.initialTitle,
                                      dismiss: { forkDraft = nil }) { title in fork(draft.atVersion, title) }
                }
            }
        }
        .padding(.horizontal, Metrics.contentPadding)
        .padding(.vertical, Metrics.md)
        .background(.bar)
    }

    @ViewBuilder private var threadMenu: some View {
        if hasThreadMenu {
            Menu {
                ForEach(threads) { item in
                    Button {
                        selectThread(item.thread)
                    } label: {
                        let label = item.title ?? "Hội thoại #\(item.thread)"
                        let archived = item.archived == true ? " · đã lưu trữ" : ""
                        Text("\(label) · \(DiscoveryText.provider(item.provider)) · v\(item.version)\(archived)")
                    }
                }
            } label: {
                Label(currentTitle ?? "Chọn hội thoại (\(threads.count))", systemImage: "list.bullet")
                    .lineLimit(1)
            }
            .frame(maxWidth: 220)
            .accessibilityLabel("Chọn hội thoại trao đổi của dự án")
        }
    }

    private var hasThreadMenu: Bool { !threads.isEmpty || currentTitle != nil }

    private func moreMenu(includesNewRun: Bool) -> some View {
        Menu {
            Button(Self.changeProjectTitle, action: changeProject)
                .disabled(!canSendCommands)
            if let actions = threadActions {
                Divider()
                Button("Đổi tên…", action: startRename).disabled(!actions.canEdit)
                Button("Tách nhánh…", action: startFork).disabled(!actions.canEdit)
                Button(actions.isArchived ? "Khôi phục" : "Lưu trữ", action: toggleArchive)
                    .disabled(!actions.canArchive)
            }
            Divider()
            Button(Self.newThreadTitle, action: openThread).disabled(!canOpenThread)
            if includesNewRun {
                Button(Self.newRunTitle, action: newRun).disabled(!canSendCommands)
            }
        } label: {
            Label("Thao tác hội thoại", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .help("Dự án, đổi tên, tách nhánh, lưu trữ và hội thoại mới")
        .accessibilityLabel("Thao tác hội thoại")
    }

    private var newThreadButton: some View {
        Button(Self.newThreadTitle, action: openThread)
            .disabled(!canOpenThread)
            .help(Self.newThreadHelp)
    }

    private var newRunButton: some View {
        Button(Self.newRunTitle, action: newRun)
            .disabled(!canSendCommands)
            .help(Self.newRunHelp)
    }
}

struct ThreadRenameDraft: Identifiable {
    let id = UUID()
    let initialTitle: String
}

struct ThreadForkDraft: Identifiable {
    let id = UUID()
    let atVersion: Int64
    let initialTitle: String
}

/// Dedicated rename popover so `@State title` initializes synchronously with the current thread title
/// before `.disabled(!RustCoreClient.validThreadTitle(title))` evaluates on the first render pass.
struct ThreadRenamePopover: View {
    @State private var title: String
    let dismiss: () -> Void
    let onSubmit: (String) -> Void

    init(initialTitle: String, dismiss: @escaping () -> Void, onSubmit: @escaping (String) -> Void) {
        _title = State(initialValue: initialTitle)
        self.dismiss = dismiss
        self.onSubmit = onSubmit
    }

    var canSubmit: Bool { RustCoreClient.validThreadTitle(title) }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Đổi tên hội thoại").bold()
            TextField("Tên hội thoại (1–200 byte)", text: $title)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .onSubmit { if canSubmit { onSubmit(title) } }
                .accessibilityLabel("Tên hội thoại mới")
            HStack {
                Spacer()
                Button("Hủy", role: .cancel, action: dismiss)
                Button("Lưu tên") { onSubmit(title) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSubmit)
            }
        }
        .padding()
    }
}

/// Dedicated fork popover so the suggested branch title enables "Tạo và mở nhánh" immediately on open.
struct ThreadForkPopover: View {
    let atVersion: Int64
    @State private var title: String
    let dismiss: () -> Void
    let onSubmit: (String) -> Void

    init(atVersion: Int64, initialTitle: String, dismiss: @escaping () -> Void, onSubmit: @escaping (String) -> Void) {
        self.atVersion = atVersion
        _title = State(initialValue: initialTitle)
        self.dismiss = dismiss
        self.onSubmit = onSubmit
    }

    var canSubmit: Bool { RustCoreClient.validThreadTitle(title) }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Tách nhánh hội thoại tại v\(atVersion)").bold()
            Text("Nhánh mới bắt đầu ở v0 với ngữ cảnh trao đổi gần nhất, không kế thừa quyền duyệt thiết kế, đội hay run cũ.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
                .frame(width: 280, alignment: .leading)
            TextField("Tên nhánh mới", text: $title)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit { if canSubmit { onSubmit(title) } }
                .accessibilityLabel("Tên nhánh hội thoại mới")
            HStack {
                Spacer()
                Button("Hủy", role: .cancel, action: dismiss)
                Button("Tạo và mở nhánh") { onSubmit(title) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSubmit)
            }
        }
        .padding()
    }
}
