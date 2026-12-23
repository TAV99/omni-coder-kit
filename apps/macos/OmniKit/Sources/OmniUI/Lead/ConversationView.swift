import OmniCore
import SwiftUI

/// The run's AI Lead thread (P7). The goal opens it; answers are advice, never approval.
struct ConversationView: View {
    let model: AppModel
    let thread: ChatThread
    /// Opens another run of this service, such as the parent of a recovered child.
    var openRun: (Int64) -> Void = { _ in }
    /// Shows the Tasks tab, where gate decisions live.
    var showTasks: () -> Void = {}
    var links = CardLinks()
    /// B2: opens an agent in the Subagents pane. Nil keeps the full cards in the thread.
    var openAgent: ((String) -> Void)? = nil
    @State private var loadingOlder = false
    /// Visible height of the thread, so a short thread can sit on the composer by its own layout.
    @State private var visibleHeight: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Metrics.lg) {
                    if let parent = thread.parent {
                        Button("Run này tiếp nối run #\(parent). Mở hội thoại cũ", systemImage: "arrow.uturn.backward") {
                            openRun(parent)
                        }
                        .buttonStyle(.link)
                        .help("Hội thoại cũ nằm ở run cha. Core không gửi lại tin cũ sang run này.")
                    }
                    if thread.hasOlder {
                        Button(loadingOlder ? "Đang tải…" : "Tải tin cũ hơn", action: { loadOlder(proxy) })
                            .disabled(loadingOlder)
                            .id("older")
                    } else {
                        GoalBubble(goal: thread.goal).id("goal")
                    }
                    ForEach(ThreadEntry.merge(thread, questions: model.desktop?.questions, agents: model.desktop?.agents,
                                              tools: model.desktop?.tools, toolSeqs: model.desktop?.toolSeqs ?? [:],
                                              replans: model.desktop?.replans ?? [],
                                              replanSeqs: model.desktop?.replanSeqs ?? [:])) { entry in
                        switch entry {
                        case .chat(let item):
                            VStack(alignment: .leading, spacing: Metrics.sm) {
                                ChatItemRow(item: item, lead: thread.lead,
                                            preview: model.desktop?.previews?.text(for: item.messageId))
                                if item.question == MemoryText.draftRequest, let answer = item.answer, let save = links.saveNote {
                                    Button("Sửa và lưu thành ghi chú…", systemImage: "square.and.pencil") { save(answer) }
                                        .help("Mở bản nháp để sửa. Chỉ khi bạn bấm Lưu thì Core mới ghi ghi chú.")
                                }
                            }
                            .id(item.messageId)
                        case .asked(let group):
                            QuestionGroupView(model: model, runID: thread.runID, group: group, lead: thread.lead)
                                .id(group.questionId)
                        case .answered(let group): AnswerRow(group: group)
                        case .agents(let deck):
                            if let openAgent {
                                DelegationCluster(model: model, deck: deck, open: openAgent)
                            } else {
                                AgentCardsGroup(model: model, deck: deck, links: links, reveal: { id in
                                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                                })
                            }
                        case .replan(let view, _):
                            ReplanRequestView(model: model, view: view, lead: thread.lead, newRun: links.newRun)
                                .id("replan-\(view.requestId)")
                        case .tool(let request, _):
                            ToolRequestView(model: model, summary: request, lead: thread.lead)
                                .id("tool-\(request.requestId)")
                        }
                    }
                    if let workerQuestions = model.desktop?.workerQuestions, !workerQuestions.isEmpty {
                        ForEach(workerQuestions) { group in
                            WorkerQuestionGroupView(
                                model: model,
                                runID: thread.runID,
                                group: group,
                                openTask: links.openTask
                            )
                            .id("worker-q-\(group.id)")
                        }
                    }
                    if let unsent = thread.unsent {
                        UnsentRow(unsent: unsent)
                    }
                }
                .padding(.horizontal, Metrics.contentPadding)
                .padding(.vertical, Metrics.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: visibleHeight, alignment: .bottom)
            }
            // The scroll view already sits inside the banners and the composer.
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { visibleHeight = $0 }
            // Opens on, and follows, the newest message. A short thread is bottom-aligned by the
            // minimum height above, not by the scroll view: its .alignment role drew the rows at the
            // bottom while hit testing and VoiceOver still placed them at the top (P15C M3).
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.top, for: .alignment)
            .onChange(of: thread.items.last?.messageId) { _, last in
                if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if model.desktop?.gate == nil, let status = model.desktop?.sessionRecovery,
                   ["available", "recovered"].contains(status.state) {
                    RecoveryBanner(status: status, open: showTasks)
                }
                if let gate = model.desktop?.gate {
                    GateBanner(gate: gate, taskIDs: Set(model.tasks.map(\.id)), canAssign: model.desktop?.canAssignFindings == true, open: {
                        if gate.isClarification, let id = gate.questionId {
                            withAnimation { proxy.scrollTo(id, anchor: .top) }
                        } else if gate.isReplan, let id = gate.requestId {
                            withAnimation { proxy.scrollTo("replan-\(id)", anchor: .top) }
                        } else if gate.isTool, let id = gate.requestId {
                            withAnimation { proxy.scrollTo("tool-\(id)", anchor: .top) }
                        } else {
                            showTasks()
                        }
                    })
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(model.desktop?.gate?.isClarification == true
                     ? "Trả lời câu hỏi bằng biểu mẫu phía trên. Tin nhắn thường không thay cho câu trả lời."
                     : model.desktop?.gate?.isTool == true
                     ? "Cho phép hoặc từ chối tra cứu bằng nút phía trên. Tin nhắn không cấp quyền chạy công cụ."
                     : model.desktop?.gate?.isReplan == true
                     ? "Xem và quyết định đề xuất đổi cấu trúc ở thẻ phía trên. Tin nhắn không đổi đồ thị."
                     : "Lead chỉ tư vấn. Duyệt, sửa kế hoạch hay giao lại việc vẫn làm bằng các nút ở Tác vụ.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.horizontal, Metrics.contentPadding)
                    .padding(.top, Metrics.sm)
                if model.desktop?.canUseStructuralReplans == true, model.desktop?.structuralReplans == true {
                    ReplanAction(model: model)
                        .padding(.horizontal, Metrics.contentPadding)
                        .padding(.top, Metrics.sm)
                }
                if model.desktop?.canUseMemory == true, links.saveNote != nil {
                    HStack {
                        Spacer()
                        DraftNoteAction(model: model, thread: thread)
                    }
                    .font(.callout)
                    .padding(.horizontal, Metrics.contentPadding)
                    .padding(.top, Metrics.sm)
                }
                ChatComposer(model: model, thread: thread)
            }
            .background(.bar)
        }
    }

    /// Keeps the first visible row in place after older rows are inserted above it.
    private func loadOlder(_ proxy: ScrollViewProxy) {
        let anchor = thread.items.first?.messageId
        loadingOlder = true
        Task {
            await model.loadOlderChat()
            loadingOlder = false
            if let anchor { proxy.scrollTo(anchor, anchor: .top) }
        }
    }
}

/// The run goal as the opening request.
struct GoalBubble: View {
    let goal: String

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text("Bạn · yêu cầu ban đầu").bold()
            Text(goal).textSelection(.enabled)
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// One question, its delivery state and, separately, the Lead's final answer.
struct ChatItemRow: View {
    let item: CoreIPC.ChatItem
    let lead: String
    /// P10 transient text while the Lead is still answering. The saved answer always wins.
    var preview: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Text("Bạn").bold())  \(Text(item.sentAt, format: .dateTime.hour().minute()).foregroundStyle(Palette.secondaryText))")
                Spacer()
                Label(Self.delivery(item.state), systemImage: Self.symbol(item.state))
                    .foregroundStyle(Self.tone(item.state).text)
                    .font(.callout)
            }
            Text(item.question).textSelection(.enabled)
            if let answer = item.answer {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.state == "failed" ? "\(lead) không trả lời được" : "\(lead) · văn bản từ CLI, chỉ để tham khảo")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Text(answer).textSelection(.enabled)
                }
                .padding(.leading, Metrics.lg)
            } else if let preview, item.unresolved {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(lead) đang viết · bản nháp trực tiếp, chưa lưu")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                    Text(preview).foregroundStyle(Palette.secondaryText)
                }
                .padding(.leading, Metrics.lg)
            } else if item.state == "undelivered" {
                Text(item.deliveredAt == nil
                     ? "Run đã dừng trước khi Lead nhận câu hỏi."
                     : "Lead đã nhận nhưng run dừng trước khi có câu trả lời.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .padding(.leading, Metrics.lg)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    static func delivery(_ state: String) -> String {
        switch state {
        case "queued": "Đang chờ Lead"
        case "delivered": "Lead đang trả lời"
        case "answered": "Đã trả lời"
        case "failed": "Trả lời lỗi"
        case "undelivered": "Không được trả lời"
        default: state
        }
    }

    static func symbol(_ state: String) -> String {
        switch state {
        case "queued": "clock"
        case "delivered": "ellipsis.bubble"
        case "answered": "checkmark.bubble"
        case "failed": "exclamationmark.bubble"
        default: "xmark.circle"
        }
    }

    static func tone(_ state: String) -> Tone {
        switch state {
        case "queued", "delivered": .active
        case "answered": .evidence
        case "failed": .error
        default: .neutral
        }
    }
}

/// A send whose receipt has not arrived. Shown apart from the thread until Core lists it.
struct UnsentRow: View {
    let unsent: UnsentChat

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack {
                Text("Bạn").bold()
                Spacer()
                Label(unsent.problem == nil ? "Đang gửi" : "Chưa rõ đã gửi",
                      systemImage: unsent.problem == nil ? "arrow.up.circle" : "questionmark.circle")
                    .foregroundStyle((unsent.problem == nil ? Tone.active : Tone.attention).text)
                    .font(.callout)
            }
            Text(unsent.text).textSelection(.enabled)
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// The gate Core is waiting on. The decision itself stays with the versioned controls.
struct GateBanner: View {
    let gate: CoreIPC.Gate
    let taskIDs: Set<String>
    let canAssign: Bool
    let open: () -> Void

    static let unassigned = "Reviewer nêu lỗi không thuộc tác vụ nào. Chọn tác vụ sẽ sửa lỗi này để gửi."
    static let stuck = "Reviewer nêu lỗi không thuộc tác vụ nào nên không gửi sửa được. Hủy run rồi giao lại với mô tả rõ hơn."

    /// No finding names a task of this run. An older Core then refuses every correction.
    static func hasNoTarget(_ gate: CoreIPC.Gate, taskIDs: Set<String>) -> Bool {
        gate.kind == "correction" && !(gate.findings ?? []).contains { taskIDs.contains($0.taskId) }
    }

    private var isStuck: Bool { !canAssign && Self.hasNoTarget(gate, taskIDs: taskIDs) }

    var body: some View {
        HStack(spacing: Metrics.md) {
            Label(title, systemImage: "person.fill.questionmark").foregroundStyle(Tone.attention.text)
            Spacer()
            if !isStuck { Button(gate.isClarification ? "Tới câu hỏi" : gate.isTool || gate.isReplan ? "Tới yêu cầu" : "Mở để quyết định", action: open) }
        }
        .padding(.horizontal, Metrics.contentPadding)
        .padding(.vertical, Metrics.sm)
        .background(.bar)
    }

    private var title: String {
        switch gate.kind {
        case "plan": "Kế hoạch v\(gate.version) đang chờ bạn duyệt"
        case "recovery": "Lead đang chờ bạn chọn cách khôi phục \(gate.taskId ?? "")"
        case "correction" where isStuck: Self.stuck
        case "correction" where Self.hasNoTarget(gate, taskIDs: taskIDs): Self.unassigned
        case "correction": "Đang chờ bạn quyết định sửa lỗi"
        case "clarification": "Lead cần bạn trả lời vài câu trước khi lập kế hoạch"
        case "tool": "Lead xin tra cứu bằng \(ToolText.name(gate.adapter ?? "?", gate.operation ?? "?")). Chờ bạn quyết định"
        case "replan": "Đề xuất đổi cấu trúc \(gate.requestId ?? "") trên đồ thị v\(gate.version). Chờ bạn quyết định"
        case "steering": "Lead đề xuất đổi chỉ dẫn \(gate.taskId ?? ""). Chờ bạn chấp nhận hoặc từ chối"
        default: "Core đang chờ bạn quyết định"
        }
    }
}

/// The P7 composer: multiline, byte-limited, one key per unresolved send.
struct ChatComposer: View {
    let model: AppModel
    let thread: ChatThread
    @State private var text = ""
    @State private var sending = false
    @FocusState private var isFocused: Bool

    private var bytes: Int { text.utf8.count }
    private var enabled: Bool { thread.canSend && model.canSendCommands && !sending }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Divider()
            if let unsent = thread.unsent, let problem = unsent.problem {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                    Label(problem, systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text)
                    Spacer()
                    Button("Bỏ tin này") { Task { await model.discardUnsentChat() } }
                    Button("Gửi lại") { resend(unsent) }
                        .disabled(!model.canSendCommands || sending)
                }
                .font(.callout)
                .padding(.horizontal, Metrics.contentPadding)
            }
            HStack(alignment: .bottom, spacing: Metrics.md) {
                TextField("Hỏi AI Lead (⌘L) · ↩ gửi, ⌥↩ xuống dòng", text: $text, axis: .vertical)
                    .lineLimit(1...8)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onSubmit(send)
                    .disabled(!enabled || thread.unsent != nil)
                    .accessibilityLabel("Câu hỏi cho AI Lead")
                Button("Gửi", action: send)
                    .disabled(!enabled || thread.unsent != nil || !thread.fits(text))
            }
            .padding(.horizontal, Metrics.contentPadding)
            HStack {
                if let autonomy = model.desktop?.executionPolicy?.autonomy {
                    Label("\(AutonomyText.title): \(AutonomyText.name(autonomy))", systemImage: "shield")
                        .help("Đã chốt khi tạo run. \(AutonomyText.always)")
                }
                if !thread.canSend {
                    Text(Self.closed(thread.status))
                }
                Spacer()
                if bytes > thread.maxTextBytes * 3 / 4 {
                    Text("\(bytes)/\(thread.maxTextBytes) byte")
                        .monospacedDigit()
                        .foregroundStyle(bytes > thread.maxTextBytes ? Tone.error.text : Palette.secondaryText)
                }
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.bottom, Metrics.md)
        }
        .background(.bar)
        .focusedSceneValue(\.focusLead, FocusLeadAction { isFocused = true })
    }

    static func closed(_ status: String) -> String {
        switch status {
        case "running": "Lead tạm không nhận tin: run đang tạm dừng, đang huỷ hoặc đã đủ tin."
        case "awaiting_human": "Run đang chờ bạn quyết định nên Lead không nhận tin mới. Hội thoại vẫn đọc được."
        default: "Run không còn chạy nên không nhận tin mới. Hội thoại vẫn đọc được."
        }
    }

    private func send() {
        let message = text
        guard thread.fits(message), thread.unsent == nil, enabled else { return }
        sending = true
        Task {
            // The text stays in the field until Core queues it.
            if await model.sendChat(message), text == message { text = "" }
            sending = false
        }
    }

    private func resend(_ unsent: UnsentChat) {
        sending = true
        Task {
            _ = await model.sendChat(unsent.text)
            sending = false
        }
    }
}

/// An interrupted run: points to the explicit recovery in Tasks. Never recovers by itself.
struct RecoveryBanner: View {
    let status: CoreIPC.RecoveryStatus
    let open: () -> Void

    var body: some View {
        HStack(spacing: Metrics.md) {
            Label(status.state == "recovered" ? "Run này đã được khôi phục sang run #\(status.recoveredId ?? 0)"
                                              : "Run bị ngắt khi Core dừng. Có thể khôi phục phiên.",
                  systemImage: "arrow.clockwise.circle")
                .foregroundStyle(Tone.attention.text)
            Spacer()
            Button("Xem cách khôi phục", action: open)
        }
        .padding(.horizontal, Metrics.contentPadding)
        .padding(.vertical, Metrics.sm)
        .background(.bar)
    }
}
