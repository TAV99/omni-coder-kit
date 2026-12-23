import OmniCore
import SwiftUI

/// A run's part of a conversation, in Core's order: questions, messages, lookups, the approved plan,
/// the team at work, then what happens now. Used by the conversation and by the run page.
struct RunRows: View {
    let model: AppModel
    let workspace: WorkspaceModel?
    let thread: ChatThread
    var links = CardLinks()
    /// Opens an agent in the side pane. Nil keeps the full cards in the thread.
    var openAgent: ((String) -> Void)?
    var openDetails: () -> Void = {}
    var reveal: (String) -> Void = { _ in }
    /// Whether the decision at the end is on screen, so nothing else has to point at it.
    @Binding var showsMoment: Bool

    var body: some View {
        let desktop = model.desktop
        let entries = ThreadEntry.merge(thread, questions: desktop?.questions, agents: desktop?.agents,
                                        tools: desktop?.tools, toolSeqs: desktop?.toolSeqs ?? [:],
                                        replans: desktop?.replans ?? [], replanSeqs: desktop?.replanSeqs ?? [:])
        let hasTeam = entries.contains { if case .agents = $0 { true } else { false } }
        ForEach(entries) { entry in
            switch entry {
            case .chat(let item):
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    ChatItemRow(item: item, lead: thread.lead, preview: desktop?.previews?.text(for: item.messageId))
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
                approvedPlan
                if let openAgent {
                    DelegationCluster(model: model, deck: deck, open: openAgent)
                } else {
                    AgentCardsGroup(model: model, deck: deck, links: links, reveal: reveal)
                }
            case .replan(let view, _):
                ReplanRequestView(model: model, view: view, lead: thread.lead, newRun: links.newRun)
                    .id("replan-\(view.requestId)")
            case .tool(let request, _):
                ToolRequestView(model: model, summary: request, lead: thread.lead)
                    .id("tool-\(request.requestId)")
            }
        }
        if !hasTeam { approvedPlan }
        ForEach(desktop?.workerQuestions ?? []) { group in
            WorkerQuestionGroupView(model: model, runID: thread.runID, group: group, openTask: links.openTask)
                .id("worker-q-\(group.id)")
        }
        if let unsent = thread.unsent {
            UnsentRow(unsent: unsent)
        }
        if let moment = RunMoment(model) {
            RunMomentView(model: model, workspace: workspace, moment: moment, openDetails: openDetails)
                .id(RunMomentView.id)
                .onScrollVisibilityChange(threshold: 0.3) { showsMoment = $0 }
        }
    }

    @ViewBuilder
    private var approvedPlan: some View {
        // An open plan is the card at the end. One the person never approved is not shown as approved.
        if let plan = model.desktop?.plan, model.desktop?.approvedPlan == plan.version {
            ApprovedPlanRow(model: model, plan: plan)
        }
    }
}

/// Points at what waits for the person when it is not on screen.
struct RunGateBanner: View {
    let model: AppModel
    let showsMoment: Bool
    let scroll: (String, UnitPoint) -> Void

    var body: some View {
        if let gate = model.desktop?.gate {
            let row = Self.row(gate)
            if row != nil || !showsMoment {
                GateBanner(gate: gate, taskIDs: Set(model.tasks.map(\.id)), canAssign: model.desktop?.canAssignFindings == true) {
                    if let row { scroll(row, .top) } else { scroll(RunMomentView.id, .top) }
                }
            }
        } else if !showsMoment, RunMoment(model) == .result {
            HStack(spacing: Metrics.md) {
                Label("Kết quả đang chờ bạn xem", systemImage: "person.fill.questionmark").foregroundStyle(Tone.attention.text)
                Spacer()
                Button("Tới thẻ") { scroll(RunMomentView.id, .top) }
            }
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.vertical, Metrics.sm)
            .background(.bar)
        } else if !showsMoment, let status = model.desktop?.sessionRecovery, ["available", "recovered"].contains(status.state) {
            RecoveryBanner(status: status) { scroll(RunMomentView.id, .bottom) }
        }
    }

    /// The talk row that holds this decision. Nil when it is the card at the end.
    static func row(_ gate: CoreIPC.Gate) -> String? {
        if gate.isClarification { return gate.questionId }
        guard let id = gate.requestId else { return nil }
        return gate.isReplan ? "replan-\(id)" : gate.isTool ? "tool-\(id)" : nil
    }
}

/// The message box of a run, with the two requests that only a live run takes.
struct RunComposer: View {
    let model: AppModel
    let thread: ChatThread
    var canSaveNotes = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let hint {
                    Text(hint).foregroundStyle(Palette.secondaryText)
                }
                if model.desktop?.canUseStructuralReplans == true, model.desktop?.structuralReplans == true {
                    ReplanAction(model: model)
                }
                if model.desktop?.canUseMemory == true, canSaveNotes {
                    DraftNoteAction(model: model, thread: thread).frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .font(.callout)
            .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.top, Metrics.sm)
            .frame(maxWidth: .infinity)
            ChatComposer(model: model, thread: thread)
        }
        .background(.bar)
    }

    private var hint: String? {
        guard let gate = model.desktop?.gate else { return nil }
        if gate.isClarification { return "Trả lời câu hỏi bằng biểu mẫu phía trên. Tin nhắn thường không thay cho câu trả lời." }
        if gate.isTool { return "Cho phép hoặc từ chối tra cứu bằng nút phía trên. Tin nhắn không cấp quyền chạy công cụ." }
        if gate.isReplan { return "Xem và quyết định đề xuất đổi cấu trúc ở thẻ phía trên. Tin nhắn không đổi đồ thị." }
        return nil
    }
}
