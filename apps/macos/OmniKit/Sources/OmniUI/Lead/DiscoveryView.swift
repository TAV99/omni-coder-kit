import OmniCore
import SwiftUI

/// The conversation with one CLI Lead: a new one, or the open thread with its hand-over card and the run it started.
/// Opening, listing and reading spend zero CLI calls; sending text or answers runs one CLI Lead turn.
struct DiscoveryView: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    let canSendCommands: Bool
    /// Opens the run page, with every task, log and form.
    var openRun: (Int64) -> Void = { _ in }
    var openTeam: (CoreIPC.LeadRequirement, String?) -> Void = { _, _ in }
    var openSettings: (SettingsPage) -> Void = { _ in }
    var links = CardLinks()
    var openAgent: ((String) -> Void)?
    @Environment(\.chatColumnWidth) private var column
    @State private var showsMoment = true
    @State private var isOpeningRun = false
    @State private var visibleHeight: CGFloat = 0
    @State private var follow = ScrollFollow()
    @State private var position = ScrollPosition()
    @State private var renamePopoverDraft: ThreadRenameDraft?
    @State private var forkPopoverDraft: ThreadForkDraft?
    @State private var showsNote = false

    private var model: AppModel { workspace.model }

    /// The run on display, when it is the one this conversation is on.
    private var run: (id: Int64, moment: RunMoment)? {
        guard let snapshot = session.snapshot, let id = model.run.flatMap({ Int64($0.id) }),
              RunPlace.shows(run: id, parent: model.desktop?.facts.parent, in: snapshot),
              let moment = RunMoment(model) else { return nil }
        return (id, moment)
    }

    /// What makes the conversation read its run: another thread, or a run handed over from this one.
    private struct RunKey: Equatable {
        var thread: Int64?
        var run: Int64?
        var isHandingOver: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            if let snapshot = session.snapshot {
                // Where this work sits in Think → Plan → Cook → Check → Review → Ship, once there is work.
                if run != nil || snapshot.design != nil || snapshot.runId != nil {
                    Group {
                        if run != nil, let stage = model.run?.stage { StageLine(current: stage) }
                        else { StageLine(office: OfficeStage.discovery(snapshot)) }
                    }
                        .padding(.horizontal, Metrics.lg)
                        .padding(.vertical, Metrics.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
            }
            if let problem = session.problem {
                problemBanner(problem)
                Divider()
            }
            if let snapshot = session.snapshot {
                transcript(snapshot)
            } else if session.threadID != nil {
                ProgressView("Đang mở cuộc trò chuyện…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NewChatView(workspace: workspace, session: session, canSendCommands: canSendCommands, openSettings: openSettings)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if session.snapshot != nil {
                // One box: it goes to the run's Lead while the run takes messages, then to this conversation again.
                if let run, let chat = model.conversation, chat.runID == run.id, chat.canSend || chat.unsent != nil {
                    RunComposer(model: model, thread: chat)
                } else {
                    DiscoveryComposer(session: session, canSendCommands: canSendCommands,
                                      isRunOver: run != nil && model.desktop?.facts.isActive == false,
                                      openNote: session.supportsThreadNote ? { showsNote = true } : nil) {
                        ChatSetupChips(workspace: workspace, session: session, openSettings: openSettings,
                                       activeRun: model.desktop?.facts.isActive == true ? run?.id : nil)
                    }
                }
            }
        }
        .sheet(isPresented: $showsNote) {
            ThreadNoteSheet(session: session, note: session.snapshot?.nextContext?.note,
                            canEdit: canSendCommands && !session.isPending && !session.isReadOnly && session.outstanding == nil)
        }
        .task(id: RunKey(thread: session.snapshot?.thread, run: session.snapshot?.currentRun, isHandingOver: session.isHandingOver)) {
            guard let snapshot = session.snapshot, snapshot.currentRun != nil else { return }
            isOpeningRun = true
            await workspace.showRun(of: snapshot)
            isOpeningRun = false
        }
        // The list of linked runs and what may be archived follow the run.
        .onChange(of: RunStep(id: model.run?.id, status: model.desktop?.status)) { _, _ in
            if run != nil, !session.isPending, !session.isSending { Task { _ = await session.refresh() } }
        }
        // The window's title already names the conversation.
        .toolbar {
            if session.snapshot != nil, session.supportsThreadLibrary {
                ToolbarItem(placement: .primaryAction) { threadMenu }
            }
        }
    }

    private struct RunStep: Equatable {
        var id: String?
        var status: String?
    }

    private var threadMenu: some View {
        let snapshot = session.snapshot
        let threadActions: ThreadMenu.Actions? = snapshot.flatMap { snapshot in
            guard session.supportsThreadLibrary else { return nil }
            let isArchived = snapshot.archived == true
            let blocked = !canSendCommands || snapshot.pending
            return ThreadMenu.Actions(
                canEdit: !blocked && !session.isReadOnly,
                isArchived: isArchived,
                canArchive: !blocked && (isArchived || !snapshot.hasActiveLinkedRun),
                archiveHelp: !isArchived && snapshot.hasActiveLinkedRun
                    ? "Không thể lưu trữ khi hội thoại còn run đang hoạt động."
                    : isArchived ? "Khôi phục hội thoại để tiếp tục trao đổi." : "Lưu trữ hội thoại (giữ lại toàn bộ lịch sử cục bộ)."
            )
        }
        return ThreadMenu(
            actions: threadActions,
            renameDraft: $renamePopoverDraft,
            forkDraft: $forkPopoverDraft,
            startRename: {
                guard let snapshot = session.snapshot else { return }
                renamePopoverDraft = ThreadRenameDraft(initialTitle: snapshot.title ?? "")
            },
            openNote: session.supportsThreadNote ? { showsNote = true } : nil,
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
            }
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

    private func transcript(_ snapshot: CoreIPC.DiscoverySnapshot) -> some View {
        let leadName = DiscoveryText.provider(snapshot.provider)
        let changes = ConversationText.changes(in: session.talk)
        return ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: next to a very long reply the guessed heights left the end of the page empty.
                // A page holds ten turns, and a long reply is laid out in small blocks.
                VStack(alignment: .leading, spacing: Metrics.lg) {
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
                            let anchor = session.talk.first?.version
                            Task {
                                if await session.loadOlder(), let anchor {
                                    proxy.scrollTo(anchor, anchor: .top)
                                }
                            }
                        }
                        .disabled(session.isLoadingOlder)
                        .id("older")
                    }

                    if session.talk.isEmpty {
                        VStack(alignment: .leading, spacing: Metrics.xs) {
                            Text("Chưa có tin nhắn").bold()
                            Text("Nhập tin ở ô bên dưới để bắt đầu với \(leadName).")
                                .foregroundStyle(Palette.secondaryText)
                        }
                        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
                    }

                    let rows = HandoverTalk.rows(session.talk)
                    let current = run?.id ?? snapshot.currentRun
                    let anchor = current.flatMap { RunPlace.anchor(of: $0, in: session.talk, runs: snapshot.runs) }
                    ForEach(RunPlace.rows(rows, run: current, anchor: anchor)) { row in
                        switch row {
                        case .step(let step):
                            LazyVStack(alignment: .leading, spacing: Metrics.lg) {
                                if let change = changes[step.entry.version] { TalkDivider(title: change) }
                                talkRow(step, snapshot: snapshot, leadName: step.entry.writer.map { DiscoveryText.provider($0.provider) } ?? leadName,
                                        isEarlierRun: step.entry.version != anchor)
                            }
                            .id(step.id)
                        case .run(let id):
                            if run != nil {
                                runRows(id, proxy: proxy)
                            } else if isOpeningRun {
                                ProgressView("Đang đọc run #\(id)…").controlSize(.small)
                            } else {
                                Button("Mở run #\(id)") { Task { await workspace.showRun(of: snapshot) } }
                            }
                        }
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

                    if workspace.supportsDesignReview && workspace.supportsTeamAssembly && (snapshot.hasChat || snapshot.design != nil) && !snapshot.hasPendingQuestions {
                        HandoverCard(
                            workspace: workspace,
                            session: session,
                            snapshot: snapshot,
                            canSendCommands: canSendCommands,
                            openRun: openRun,
                            isRunActive: run.map { ![.accepted, .rejected, .stopped].contains($0.moment) } ?? false,
                            showsRun: run != nil,
                            openTeam: openTeam
                        )
                        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
                        .id(cardID(snapshot))
                    }
                    Color.clear.frame(height: 0).id(Self.end)
                }
                .frame(maxWidth: column - Metrics.scrollBar, alignment: .leading)
                .padding(.horizontal, Metrics.contentPadding)
                .padding(.vertical, Metrics.xl)
                .frame(maxWidth: .infinity)
                .frame(minHeight: visibleHeight, alignment: .bottom)
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { visibleHeight = $0 }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.top, for: .alignment)
            .followsEnd($follow, position: $position, isLive: session.isPending && !session.isHandingOver)
            .onChange(of: session.talk.last?.version) { _, last in
                follow.restart()
                // The steps of a hand-over are written above its card. The card and its button stay in view.
                if session.isHandingOver {
                    proxy.scrollTo(cardID(snapshot), anchor: .bottom)
                } else if last != nil {
                    withAnimation { position.scrollTo(edge: .bottom) }
                }
            }
            .onChange(of: session.isHandingOver) { _, isRunning in
                if !isRunning, snapshot.runId == nil { proxy.scrollTo(cardID(snapshot), anchor: .bottom) }
            }
            .onChange(of: model.conversation?.items.last?.messageId) { old, last in
                if old != nil, run != nil, let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
            }
            // A decision is read from its first line. Anything else follows the end of the conversation.
            .onChange(of: run?.moment) { _, moment in
                guard let moment else { return }
                withAnimation {
                    if moment.needsPerson { proxy.scrollTo(RunMomentView.id, anchor: .top) }
                    else { proxy.scrollTo(Self.end, anchor: .bottom) }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if run != nil {
                    RunGateBanner(model: model, showsMoment: showsMoment) { id, anchor in
                        withAnimation { proxy.scrollTo(id, anchor: anchor) }
                    }
                }
            }
        }
    }

    private func talkRow(_ row: HandoverTalk.Row, snapshot: CoreIPC.DiscoverySnapshot, leadName: String, isEarlierRun: Bool) -> some View {
        let entry = row.entry
        return VStack(alignment: .leading, spacing: Metrics.xs) {
            DiscoveryEntryRow(
                entry: entry,
                leadName: leadName,
                previousQuestions: questionsBefore(entry.version),
                isLatestActiveQuestions: entry.version == snapshot.version && session.activeQuestions != nil,
                designOnCard: snapshot.runId == nil ? snapshot.design?.digest : nil,
                handedTo: row.team,
                session: session,
                resend: resend(entry),
                goOn: goOn(entry),
                checkCLI: { openSettings(.cli) }
            )
            // Only the newest run continues here. An earlier one keeps its page.
            if isEarlierRun, entry.op == "design_start_plan", let earlier = entry.runId {
                Button("Xem run #\(earlier)") { openRun(earlier) }.buttonStyle(.link).font(.callout)
            }
        }
    }

    @ViewBuilder
    private func runRows(_ id: Int64, proxy: ScrollViewProxy) -> some View {
        if let chat = model.conversation, chat.runID == id {
            if chat.hasOlder {
                Button("Tải tin cũ hơn của run này") { Task { await model.loadOlderChat() } }
            }
            RunRows(model: model, workspace: workspace, thread: chat, links: links, openAgent: openAgent,
                    openDetails: { openRun(id) }, reveal: { row in withAnimation { proxy.scrollTo(row, anchor: .center) } },
                    showsMoment: $showsMoment)
        } else if let moment = RunMoment(model) {
            // A run without a Lead conversation still has its decisions.
            RunMomentView(model: model, workspace: workspace, moment: moment, openDetails: { openRun(id) })
                .id(RunMomentView.id)
                .onScrollVisibilityChange(threshold: 0.3) { showsMoment = $0 }
        }
    }

    /// Only the newest message can be sent again: an older one would answer out of order.
    private func resend(_ entry: CoreIPC.DiscoveryEntry) -> (() -> Void)? {
        guard entry.state == "failed", entry.version == session.talk.last?.version, let text = entry.inputText,
              canSendCommands, session.canSendText else { return nil }
        return { Task { _ = entry.op == "design_propose" ? await session.proposeDesign(text: text) : await session.sendText(text) } }
    }

    /// A reply that stopped halfway goes on with an ordinary message.
    private func goOn(_ entry: CoreIPC.DiscoveryEntry) -> (() -> Void)? {
        guard entry.isPartial, entry.version == session.talk.last?.version, canSendCommands, session.canSendText else { return nil }
        return { Task { _ = await session.sendText(ConversationText.goOn) } }
    }

    private static let end = "conversation-end"

    private func cardID(_ snapshot: CoreIPC.DiscoverySnapshot) -> String { "handover-\(snapshot.thread)" }

    private func questionsBefore(_ version: Int64) -> [CoreIPC.Question] {
        session.entries.last(where: { $0.version < version && $0.questions != nil })?.questions ?? []
    }
}

/// One step of the talk: what the person wrote, then the Lead's untrusted reply, a result or a safe failure.
struct DiscoveryEntryRow: View {
    let entry: CoreIPC.DiscoveryEntry
    let leadName: String
    let previousQuestions: [CoreIPC.Question]
    let isLatestActiveQuestions: Bool
    /// The design the hand-over card shows in full, so the talk does not repeat it.
    var designOnCard: String?
    /// The team and workers of a finished hand-over.
    var handedTo: String?
    var session: DiscoverySession?
    var resend: (() -> Void)?
    var goOn: (() -> Void)?
    var checkCLI: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            step
            // Rows with their own buttons stay outside the combined text too.
            // The composer bar owns "Hủy lượt": it stays on screen while this row can scroll away.
            if entry.isPending, let session {
                LiveReplyView(session: session, leadName: leadName)
            } else if entry.state == "failed" {
                FailedTurnView(entry: entry, leadName: leadName, resend: resend, checkCLI: checkCLI)
            } else if entry.state == "done", let reply = entry.reply {
                Text(leadName)
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                if let thought = session?.thoughts[entry.version] { FinishedThoughtRow(thought: thought) }
                ReplyText(text: reply)
                if reply.utf8.count > ReplyText.wholeBytes { CopyReplyButton(text: reply) }
                ForEach(ConversationText.notes(entry), id: \.self) { note in
                    Text(note).font(.callout).foregroundStyle(Palette.secondaryText)
                }
                if entry.isPartial {
                    HStack(spacing: Metrics.md) {
                        Text("Câu trả lời bị ngắt.").foregroundStyle(Palette.secondaryText)
                        if let goOn { Button("Viết tiếp", action: goOn).controlSize(.small) }
                    }
                    .font(.callout)
                }
                if let asked = entry.questions, !asked.isEmpty, !isLatestActiveQuestions {
                    ForEach(asked) { QuestionSummary(question: $0) }
                }
            }
            // Outside the combined text, so its button still answers on its own.
            ProjectReadsRow(reads: entry.projectReads, isPending: entry.isPending)
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
    }

    private var step: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            if isMessage {
                bubble
            } else {
                Text(actorLabel).font(.callout.bold()).help(when)
            }

            if entry.op == "team_propose" || entry.op == "team_route" {
                let workersDesc = entry.selectedWorkers.map { $0.joined(separator: ", ") } ?? "Lead gợi ý"
                Text("\(entry.presetName ?? "—") · \(workersDesc)")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            } else if entry.op == "design_start_plan", let runID = entry.runId {
                Text(([handedTo].compactMap { $0 } + ["Run #\(runID)"]).joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(Tone.evidence.text)
            }

            if entry.state == "done", let design = entry.designOutput {
                if design.digest == designOnCard {
                    Text("Bản hiện tại nằm ở thẻ bên dưới.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                } else {
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        Text(design.goal).bold().textSelection(.enabled)
                        Text(design.approach).font(.callout).textSelection(.enabled)
                    }
                }
            } else if entry.state == "done", entry.selectedWorkers == nil, let assembly = entry.assemblyOutput {
                // Workers the person picked need no reason.
                Text(assembly.reason).font(.callout).textSelection(.enabled)
            } else if entry.state == "interrupted" {
                Text("Lượt này bị ngắt khi Core dừng và không tự chạy lại. Bạn có thể gửi lại một lượt mới khi sẵn sàng.")
                    .font(.callout)
                    .foregroundStyle(Tone.attention.text)
                } else if entry.state == "cancelled" {
                Text("Lượt đã được hủy theo yêu cầu của bạn.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                } else if entry.isUnknownState {
                Label("Trạng thái “\(entry.state)” chưa được phiên bản này nhận diện. Hội thoại được giữ ở chế độ chỉ đọc.",
                      systemImage: "lock")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var actorLabel: String {
        switch entry.op {
        case "design_propose": entry.state == "done" ? "\(leadName) đã soạn bản giao việc" : "Soạn bản giao việc"
        case "design_edit": "Bạn đã sửa bản giao việc"
        case "design_decide": entry.designDecision == .reject ? "Bạn đã bỏ bản giao việc" : "Bạn đã duyệt bản giao việc"
        case "team_propose": "Đội đã kiểm tra"
        case "team_route": "Định tuyến đội"
        case "design_start_plan": "Bạn đã giao việc"
        default: entry.inputAnswers != nil ? "Bạn đã trả lời" : "Bạn"
        }
    }

    /// What the person wrote. Everything else in the talk is a step or an answer.
    private var isMessage: Bool { entry.inputText != nil || entry.inputAnswers != nil }

    private var when: String {
        "\(entry.at.formatted(date: .abbreviated, time: .shortened)) · v\(entry.version) · \(DiscoveryText.state(entry.state))"
    }

    private var bubble: some View {
        HStack(spacing: 0) {
            Spacer(minLength: Metrics.contentPadding)
            Group {
                if let text = entry.inputText {
                    Text(text).textSelection(.enabled)
                } else if let answers = entry.inputAnswers {
                    DiscoveryAnswerSummaryView(answers: answers, previousQuestions: previousQuestions)
                }
            }
            .padding(.horizontal, Metrics.lg)
            .padding(.vertical, Metrics.sm)
            .background(.quaternary, in: .rect(cornerRadius: Metrics.groupRadius))
            .help(when)
            .accessibilityLabel("\(actorLabel): \(entry.inputText ?? "")")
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
            title: "Trò chuyện",
            subtitle: session.snapshot.map { "Hội thoại #\($0.thread) · v\($0.version)" } ?? workspace.projectName
        ) {
            if let snapshot = session.snapshot {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text("Phiên hiện tại").bold()
                    Text("Dự án: \(workspace.projectName)").font(.callout)
                    Text("CLI: \(DiscoveryText.leadLine(snapshot.leadRequirement))")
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
                Text("Mỗi tin nhắn chỉ gửi tới một CLI. Chưa có preset, worker, quyền ghi tệp hay run nào được tạo. Tin nhắn chỉ nằm trong cơ sở dữ liệu cục bộ của Core và không ghi vào Nhật ký hoạt động.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                if let setting = session.projectRead {
                    Text(setting.allowed ? "CLI được đọc tệp của dự án. Tắt trong Cài đặt › Quyền riêng tư."
                                         : "CLI không đọc được tệp nào của dự án. Bật trong Cài đặt › Quyền riêng tư.")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            }

            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Thiết kế & đội").bold()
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
                    Text("Sẵn sàng soạn bản giao việc tại v\(handoff.version).")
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
            return "Đang chờ lượt này hoàn tất."
        }
        if snapshot.hasPendingQuestions {
            return "Trả lời hết câu hỏi hiện tại trước khi đề xuất thiết kế."
        }
        if session.isReadOnly {
            return "Hội thoại đang ở chế độ chỉ đọc."
        }
        if !snapshot.hasChat {
            return "Cần ít nhất một lượt trò chuyện hoàn tất."
        }
        return "Hội thoại chưa sẵn sàng."
    }
}

/// What can be done with the open conversation, in one toolbar menu.
struct ThreadMenu: View {
    struct Actions {
        var canEdit: Bool
        var isArchived: Bool
        var canArchive: Bool
        var archiveHelp: String
    }

    let actions: Actions?
    @Binding var renameDraft: ThreadRenameDraft?
    @Binding var forkDraft: ThreadForkDraft?
    var startRename: () -> Void = {}
    /// Nil for a Core that keeps no note.
    var openNote: (() -> Void)?
    var startFork: () -> Void = {}
    var rename: (String) -> Void = { _ in }
    var fork: (Int64, String) -> Void = { _, _ in }
    var toggleArchive: () -> Void = {}

    var body: some View {
        if let actions { menu(actions) }
    }

    private func menu(_ actions: Actions) -> some View {
        Menu {
            Button("Đổi tên…", action: startRename).disabled(!actions.canEdit)
            Button("Tách nhánh…", action: startFork).disabled(!actions.canEdit)
            if let openNote { Button("Ghi nhớ…", action: openNote) }
            Divider()
            Button(actions.isArchived ? "Khôi phục" : "Lưu trữ", action: toggleArchive)
                .disabled(!actions.canArchive)
                .help(actions.archiveHelp)
        } label: {
            Label("Thao tác với cuộc trò chuyện", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("Đổi tên, tách nhánh hoặc lưu trữ")
        // Both popovers point at the menu that opened them.
        .popover(item: $renameDraft, arrowEdge: .bottom) { draft in
            ThreadRenamePopover(initialTitle: draft.initialTitle, dismiss: { renameDraft = nil }, onSubmit: rename)
        }
        .background {
            Color.clear.popover(item: $forkDraft, arrowEdge: .bottom) { draft in
                ThreadForkPopover(atVersion: draft.atVersion, initialTitle: draft.initialTitle,
                                  dismiss: { forkDraft = nil }) { title in fork(draft.atVersion, title) }
            }
        }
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
