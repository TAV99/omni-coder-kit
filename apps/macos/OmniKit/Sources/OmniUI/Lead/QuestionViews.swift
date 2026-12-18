import OmniCore
import SwiftUI

/// One row of the Lead thread: a chat message, or a question group opening or being answered.
/// Ordered by Core event sequence so P7 and P8 history read as one conversation.
enum ThreadEntry: Identifiable {
    case chat(CoreIPC.ChatItem)
    case asked(CoreIPC.QuestionGroup)
    case answered(CoreIPC.QuestionGroup)
    /// All delegated work as one group, placed where the first card began.
    case agents(AgentDeck)
    /// P12: one Lead lookup, at the position Core opened it.
    case tool(CoreIPC.ToolSummary, seq: Int64)
    /// P13: one structural request, at the position Core first recorded it.
    case replan(CoreIPC.ReplanView, seq: Int64)

    var id: String {
        switch self {
        case .chat(let item): "chat-\(item.messageId)"
        case .asked(let group): "asked-\(group.questionId)"
        case .answered(let group): "answered-\(group.questionId)"
        case .agents: "agents"
        case .tool(let request, _): "tool-\(request.requestId)"
        case .replan(let view, _): "replan-\(view.requestId)"
        }
    }

    var seq: Int64 {
        switch self {
        case .chat(let item): item.sentSeq
        case .asked(let group): group.openedSeq
        case .answered(let group): group.answeredSeq ?? group.openedSeq
        case .agents(let deck): deck.cards.first?.firstSeq ?? 0
        case .tool(_, let seq): seq
        case .replan(_, let seq): seq
        }
    }

    /// While older chat pages are not loaded, questions older than the first loaded message wait too.
    static func merge(_ thread: ChatThread, questions: CoreIPC.QuestionHistory?, agents: AgentDeck? = nil,
                      tools: CoreIPC.ToolsView? = nil, toolSeqs: [String: Int64] = [:],
                      replans: [CoreIPC.ReplanView] = [], replanSeqs: [String: Int64] = [:]) -> [ThreadEntry] {
        let groups = questions?.id == thread.runID ? questions?.groups ?? [] : []
        let floor = thread.hasOlder ? thread.items.first?.sentSeq ?? .max : .min
        var entries = thread.items.map(ThreadEntry.chat)
        // A request with no known position (no timeline) goes last: it is the newest planning step.
        for request in tools?.id == thread.runID ? tools?.requests ?? [] : [] {
            let seq = toolSeqs[request.requestId] ?? .max
            if seq >= floor { entries.append(.tool(request, seq: seq)) }
        }
        for view in replans where view.id == thread.runID {
            let seq = replanSeqs[view.requestId] ?? .max
            if seq >= floor { entries.append(.replan(view, seq: seq)) }
        }
        for group in groups {
            if group.openedSeq >= floor { entries.append(.asked(group)) }
            if let seq = group.answeredSeq, seq >= floor { entries.append(.answered(group)) }
        }
        // Cards are shown even while older chat pages wait: they are the run's current work.
        if let agents, agents.runID == thread.runID, let first = agents.cards.first {
            entries.append(.agents(agents))
            if first.firstSeq < floor { return [entries.removeLast()] + entries.sorted { $0.seq < $1.seq } }
        }
        return entries.sorted { $0.seq < $1.seq }
    }
}

/// A clarification group. Inputs exist only while Core's live gate is this group and version.
struct QuestionGroupView: View {
    let model: AppModel
    let runID: Int64
    let group: CoreIPC.QuestionGroup
    let lead: String
    @State private var submitting = false

    private var gate: CoreIPC.Gate? { model.desktop?.gate }
    private var live: Bool { gate?.opens(group) == true }
    private var pending: PendingAnswer? {
        model.desktop?.pendingAnswer.flatMap { $0.questionId == group.questionId && $0.version == group.version ? $0 : nil }
    }
    private var key: String { AppModel.draftKey(run: runID, group: group) }
    private var draft: QuestionDraft { model.questionDrafts[key] ?? QuestionDraft() }
    private var paused: Bool { model.desktop?.status != "running" }
    private var editable: Bool { live && pending == nil && !submitting && model.canSendCommands && !paused }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(lead) hỏi trước khi lập kế hoạch").bold()
                Spacer()
                Label(stateTitle, systemImage: stateSymbol)
                    .font(.callout)
                    .foregroundStyle(stateTone.text)
            }
            ForEach(group.questions) { question in
                if live {
                    QuestionInput(question: question, draft: binding, disabled: !editable)
                } else {
                    QuestionSummary(question: question)
                }
            }
            if live { footer }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Câu hỏi của \(lead), \(stateTitle)")
    }

    @ViewBuilder
    private var footer: some View {
        let problems = draft.problems(for: group.questions)
        if let pending {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                Label(pending.problem ?? "Đang gửi câu trả lời…",
                      systemImage: pending.problem == nil ? "arrow.up.circle" : "questionmark.circle")
                    .foregroundStyle((pending.problem == nil ? Tone.active : Tone.attention).text)
                Spacer()
                if pending.problem != nil {
                    Button("Bỏ lần gửi này") { Task { await model.discardPendingAnswer() } }
                    Button("Gửi lại") { submit(pending.answers) }
                        .disabled(submitting || !model.canSendCommands)
                }
            }
            .font(.callout)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                if paused {
                    Text("Run đang tạm dừng. Tiếp tục run rồi gửi câu trả lời.")
                } else if let first = problems.first {
                    Text(first)
                } else {
                    Text("Câu trả lời chỉ giúp Lead lập kế hoạch. Bạn vẫn duyệt kế hoạch riêng.")
                }
                Spacer()
                Button(submitting ? "Đang gửi…" : "Gửi câu trả lời") { submit(draft.answers(for: group.questions)) }
                    .disabled(!editable || !problems.isEmpty)
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
        }
    }

    private var binding: Binding<QuestionDraft> {
        Binding(get: { draft }, set: { model.questionDrafts[key] = $0 })
    }

    private func submit(_ answers: [CoreIPC.QuestionAnswer]) {
        submitting = true
        Task {
            await model.answerQuestions(group, answers: answers)
            submitting = false
        }
    }

    private var stateTitle: String {
        switch group.state {
        case "answered": "Đã trả lời"
        case "interrupted": "Bị ngắt, không trả lời được nữa"
        case "open" where live: "Đang chờ bạn trả lời"
        case "open": "Chưa trả lời"
        default: group.state
        }
    }

    private var stateSymbol: String {
        switch group.state {
        case "answered": "checkmark.circle"
        case "interrupted": "xmark.circle"
        default: "questionmark.bubble"
        }
    }

    private var stateTone: Tone {
        switch group.state {
        case "answered": .evidence
        case "interrupted": .neutral
        default: live ? .attention : .neutral
        }
    }
}

/// Text, single or multiple choice. Recommendations are marked, never preselected.
struct QuestionInput: View {
    let question: CoreIPC.Question
    @Binding var draft: QuestionDraft
    let disabled: Bool
    var focusedQuestion: FocusState<String?>.Binding? = nil
    private static let otherTag = "\u{1}other"

    private var singleTags: [String] {
        var tags = (question.choices ?? []).map(\.id)
        if question.allowOther == true { tags.append(Self.otherTag) }
        return tags
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(question.required ? question.label : "\(question.label) (không bắt buộc)")
                .accessibilityAddTraits(.isHeader)
            switch question.type {
            case "single": single
            case "multiple": multiple
            default:
                textField
            }
        }
        .disabled(disabled)
    }

    @ViewBuilder
    private var textField: some View {
        let base = TextField("Câu trả lời", text: text(\.text), axis: .vertical)
            .lineLimit(1...5)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(question.label)
        if let focusedQuestion {
            base.focused(focusedQuestion, equals: question.id)
        } else {
            base
        }
    }

    @ViewBuilder
    private var single: some View {
        let choices = question.choices ?? []
        VStack(alignment: .leading, spacing: Metrics.xs) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { idx, choice in
                let row = ChoiceRow(
                    title: Self.title(choice),
                    isRadio: true,
                    isSelected: singleSelection.wrappedValue == choice.id,
                    disabled: disabled,
                    onActivate: { selectSingle(choice.id) },
                    onStep: stepSingle(by:)
                )
                if idx == 0, let focusedQuestion {
                    row.focused(focusedQuestion, equals: question.id)
                } else {
                    row
                }
            }
            if question.allowOther == true {
                let otherRow = ChoiceRow(
                    title: "Khác",
                    isRadio: true,
                    isSelected: singleSelection.wrappedValue == Self.otherTag,
                    disabled: disabled,
                    onActivate: { selectSingle(Self.otherTag) },
                    onStep: stepSingle(by:)
                )
                if choices.isEmpty, let focusedQuestion {
                    otherRow.focused(focusedQuestion, equals: question.id)
                } else {
                    otherRow
                }
                if draft.other[question.id] != nil {
                    otherField
                }
            }
            if !question.required, (draft.selected[question.id]?.isEmpty == false || draft.other[question.id] != nil) {
                Button("Bỏ chọn") {
                    draft.selected[question.id] = nil
                    draft.other[question.id] = nil
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question.label)
    }

    @ViewBuilder
    private var multiple: some View {
        let choices = question.choices ?? []
        VStack(alignment: .leading, spacing: Metrics.xs) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { idx, choice in
                let binding = checked(choice.id)
                let row = ChoiceRow(
                    title: Self.title(choice),
                    isRadio: false,
                    isSelected: binding.wrappedValue,
                    disabled: disabled,
                    onActivate: { binding.wrappedValue.toggle() }
                )
                if idx == 0, let focusedQuestion {
                    row.focused(focusedQuestion, equals: question.id)
                } else {
                    row
                }
            }
            if question.allowOther == true {
                let otherRow = ChoiceRow(
                    title: "Khác",
                    isRadio: false,
                    isSelected: otherChecked.wrappedValue,
                    disabled: disabled,
                    onActivate: { otherChecked.wrappedValue.toggle() }
                )
                if choices.isEmpty, let focusedQuestion {
                    otherRow.focused(focusedQuestion, equals: question.id)
                } else {
                    otherRow
                }
                if draft.other[question.id] != nil { otherField }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question.label)
    }

    private func selectSingle(_ tag: String) {
        var updated = draft
        if tag == Self.otherTag {
            updated.selected[question.id] = []
            updated.other[question.id] = updated.other[question.id] ?? ""
        } else {
            updated.selected[question.id] = [tag]
            updated.other[question.id] = nil
        }
        draft = updated
    }

    private func stepSingle(by delta: Int) -> KeyPress.Result {
        let tags = singleTags
        guard !disabled, !tags.isEmpty else { return .ignored }
        let current = singleSelection.wrappedValue
        if let idx = tags.firstIndex(of: current) {
            let next = (idx + delta + tags.count) % tags.count
            selectSingle(tags[next])
        } else {
            selectSingle(delta >= 0 ? tags[0] : tags[tags.count - 1])
        }
        return .handled
    }

    private var otherField: some View {
        TextField("Câu trả lời khác", text: text(\.other))
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Câu trả lời khác cho \(question.label)")
    }

    static func title(_ choice: CoreIPC.QuestionChoice) -> String {
        choice.recommended == true ? "\(choice.label) · Lead đề xuất" : choice.label
    }

    private func text(_ path: WritableKeyPath<QuestionDraft, [String: String]>) -> Binding<String> {
        Binding(get: { draft[keyPath: path][question.id] ?? "" },
                set: { draft[keyPath: path][question.id] = $0 })
    }

    private var singleSelection: Binding<String> {
        Binding(get: {
            draft.other[question.id] != nil ? Self.otherTag : draft.selected[question.id]?.first ?? ""
        }, set: { tag in
            if tag == Self.otherTag {
                draft.selected[question.id] = []
                draft.other[question.id] = draft.other[question.id] ?? ""
            } else {
                draft.selected[question.id] = [tag]
                draft.other[question.id] = nil
            }
        })
    }

    private func checked(_ id: String) -> Binding<Bool> {
        Binding(get: { draft.selected[question.id]?.contains(id) == true },
                set: { on in
                    var set = draft.selected[question.id] ?? []
                    if on { set.insert(id) } else { set.remove(id) }
                    draft.selected[question.id] = set
                })
    }

    private var otherChecked: Binding<Bool> {
        Binding(get: { draft.other[question.id] != nil },
                set: { draft.other[question.id] = $0 ? draft.other[question.id] ?? "" : nil })
    }
}

/// Unified keyboard-focusable radio/checkbox row that participates in macOS Tab navigation even
/// when System Keyboard Navigation is off, while preserving Command+Return submission.
private struct ChoiceRow: View {
    let title: String
    let isRadio: Bool
    let isSelected: Bool
    let disabled: Bool
    let onActivate: () -> Void
    var onStep: ((Int) -> KeyPress.Result)? = nil

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: symbol)
                .foregroundStyle(isSelected ? Color.accentColor : Palette.secondaryText)
            Text(title)
                .foregroundStyle(.primary)
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !disabled else { return }
            onActivate()
        }
        .focusable(!disabled)
        .onKeyPress { press in
            guard !disabled, press.modifiers.isEmpty else { return .ignored }
            switch press.key {
            case .space, .return:
                onActivate()
                return .handled
            case .downArrow:
                return onStep?(1) ?? .ignored
            case .upArrow:
                return onStep?(-1) ?? .ignored
            default:
                if press.characters == " " {
                    onActivate()
                    return .handled
                }
                return .ignored
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? "Đã chọn" : "Chưa chọn")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            guard !disabled else { return }
            onActivate()
        }
    }

    private var symbol: String {
        if isRadio {
            return isSelected ? "inset.filled.circle" : "circle"
        }
        return isSelected ? "checkmark.square.fill" : "square"
    }
}

/// A question from history, without inputs.
struct QuestionSummary: View {
    let question: CoreIPC.Question

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(question.label)
            if let choices = question.choices {
                Text(choices.map(QuestionInput.title).joined(separator: " · ") + (question.allowOther == true ? " · Khác" : ""))
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The saved answers, placed at the sequence where Core recorded them.
struct AnswerRow: View {
    let group: CoreIPC.QuestionGroup

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text("Bạn đã trả lời").bold()
            ForEach(group.questions) { question in
                VStack(alignment: .leading, spacing: 2) {
                    Text(question.label).font(.callout).foregroundStyle(Palette.secondaryText)
                    Text(Self.value(question, group.answers?.first { $0.id == question.id }))
                        .textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
    }

    static func value(_ question: CoreIPC.Question, _ answer: CoreIPC.QuestionAnswer?) -> String {
        guard let answer else { return "Bỏ qua" }
        if let text = answer.text { return text }
        let labels = (answer.selected ?? []).map { id in question.choices?.first { $0.id == id }?.label ?? id }
        return (labels + [answer.other.map { "Khác: \($0)" }].compactMap { $0 }).joined(separator: ", ")
    }
}

/// Active P8-typed clarification group inside pre-run discovery (Lead P2).
/// Failed answers leave the group open and keep the user's draft intact.
struct DiscoveryQuestionGroupView: View {
    @Bindable var session: DiscoverySession
    let questions: [CoreIPC.Question]
    let lead: String
    let canSendCommands: Bool
    @FocusState private var focusedQuestion: String?

    private var editable: Bool { session.canAnswerQuestions && canSendCommands }
    private var problems: [String] { session.questionDraft.problems(for: questions) }
    private var focusIdentity: String {
        "\(session.threadID ?? 0)-\(session.lastReadVersion)-\(questions.map(\.id).joined(separator: ","))-\(editable)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(lead) cần bạn làm rõ thêm").bold()
                Spacer()
                Label(
                    session.isPending ? "Đang gửi câu trả lời…" : "Đang chờ bạn trả lời",
                    systemImage: session.isPending ? "ellipsis.bubble" : "questionmark.bubble"
                )
                .font(.callout)
                .foregroundStyle((session.isPending ? Tone.active : Tone.attention).text)
            }

            ForEach(questions) { question in
                QuestionInput(
                    question: question,
                    draft: $session.questionDraft,
                    disabled: !editable,
                    focusedQuestion: $focusedQuestion
                )
            }

            if let outstanding = session.outstanding, case .answers = outstanding.payload {
                DiscoveryOutstandingBar(session: session, outstanding: outstanding, canSendCommands: canSendCommands)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                    if let first = problems.first {
                        Text(first)
                    } else {
                        Text("Gửi câu trả lời chạy 1 lượt gọi CLI Lead. Dùng Tab, ↑/↓, Space để chọn và ⌘↩ để gửi.")
                    }
                    Spacer()
                    Button(session.isSending ? "Đang gửi…" : "Gửi câu trả lời") {
                        Task { _ = await session.sendAnswers() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!editable || !problems.isEmpty)
                    .help("Gửi câu trả lời tới CLI Lead (⌘↩ · 1 lượt gọi CLI).")
                }
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .background(Palette.secondaryText.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Nhóm câu hỏi của \(lead) trong trao đổi trước khi tạo run")
        .task(id: focusIdentity) {
            guard editable, let firstID = questions.first?.id else { return }
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, editable, focusedQuestion == nil else { return }
            focusedQuestion = firstID
        }
    }
}

/// Historical typed answers saved in a discovery entry.
struct DiscoveryAnswerSummaryView: View {
    let answers: [CoreIPC.QuestionAnswer]
    let previousQuestions: [CoreIPC.Question]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            if previousQuestions.isEmpty {
                ForEach(answers, id: \.id) { answer in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(answer.id).font(.callout).foregroundStyle(Palette.secondaryText)
                        Text(Self.rawValue(answer)).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else {
                ForEach(previousQuestions) { question in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(question.label).font(.callout).foregroundStyle(Palette.secondaryText)
                        Text(AnswerRow.value(question, answers.first { $0.id == question.id }))
                            .textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private static func rawValue(_ answer: CoreIPC.QuestionAnswer) -> String {
        if let text = answer.text { return text }
        let parts = (answer.selected ?? []) + [answer.other.map { "Khác: \($0)" }].compactMap { $0 }
        return parts.isEmpty ? "Bỏ qua" : parts.joined(separator: ", ")
    }
}

/// Lead P4: inline task-bound worker question card inside the Lead conversation.
/// Identifies task, executor and turn before sending, scopes draft/key strictly per `(run, task, turn, request)`,
/// retires input when the turn stops or pauses, and keeps sibling tasks visible.
struct WorkerQuestionGroupView: View {
    let model: AppModel
    let runID: Int64
    let group: CoreIPC.WorkerQuestionGroup
    let openTask: (String) -> Void
    @State private var sending = false
    @State private var validationError: String?

    private var draftKey: String { AppModel.workerDraftKey(run: runID, group: group) }
    private var live: Bool { model.desktop?.canAnswerWorkerQuestion(group) == true }
    private var outstanding: CoreIPC.WorkerAnswerOutstanding? {
        model.desktop?.pendingWorkerAnswers[group.id]
    }
    private var draft: Binding<QuestionDraft> {
        Binding(
            get: { model.workerQuestionDrafts[draftKey] ?? QuestionDraft() },
            set: { model.workerQuestionDrafts[draftKey] = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                Label("Worker \(group.executor) hỏi ở tác vụ \(group.taskId)", systemImage: "questionmark.bubble.fill")
                    .font(.headline)
                    .foregroundStyle(live ? Tone.attention.text : Palette.secondaryText)
                Spacer()
                Text("Lượt #\(group.turnId) · \(group.requestId)")
                    .font(.caption)
                    .monospaced()
                    .foregroundStyle(Palette.secondaryText)
                Button("Mở thẻ tác vụ") { openTask(group.taskId) }
                    .buttonStyle(.link)
                    .font(.callout)
            }

            Text("Câu trả lời chỉ gửi cho \(group.executor) ở tác vụ \(group.taskId) (lượt #\(group.turnId)). Các tác vụ khác trong cùng đợt vẫn chạy độc lập và không đổi quyền tệp.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)

            if let outstanding {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Label(outstanding.problem ?? "Đang gửi câu trả lời cho worker…",
                          systemImage: outstanding.problem == nil ? "arrow.up.circle" : "exclamationmark.triangle")
                        .foregroundStyle((outstanding.problem == nil ? Tone.active : Tone.attention).text)
                    Spacer()
                    if outstanding.problem != nil {
                        Button("Bỏ") {
                            Task { await model.discardWorkerAnswer(storageKey: group.id) }
                        }
                        Button("Gửi lại đúng câu trả lời cũ") {
                            Task {
                                sending = true
                                defer { sending = false }
                                _ = await model.retryWorkerAnswer(storageKey: group.id)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(sending || !model.canSendCommands)
                    }
                }
                .font(.callout)
                .padding(Metrics.sm)
                .background(Tone.attention.mark.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
            }

            ForEach(group.questions) { question in
                QuestionInput(
                    question: question,
                    draft: draft,
                    disabled: !live || sending || outstanding != nil || !model.canSendCommands
                )
            }

            if let validationError {
                Text(validationError)
                    .font(.callout)
                    .foregroundStyle(Tone.error.text)
            }

            HStack(spacing: Metrics.md) {
                if live {
                    Button(sending ? "Đang gửi…" : "Gửi câu trả lời cho \(group.executor) (\(group.taskId))") {
                        submit()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(sending || outstanding != nil || !model.canSendCommands)
                } else {
                    Label("Lượt đang tạm dừng hoặc đã kết thúc — không thể gửi câu trả lời cho yêu cầu này.",
                          systemImage: "pause.circle")
                        .font(.callout)
                        .foregroundStyle(Palette.secondaryText)
                }
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: Metrics.contentMaxWidth, alignment: .leading)
        .background(Tone.attention.mark.opacity(0.06), in: .rect(cornerRadius: Metrics.rowRadius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Câu hỏi của worker \(group.executor) cho tác vụ \(group.taskId)")
    }

    private func submit() {
        let current = model.workerQuestionDrafts[draftKey] ?? QuestionDraft()
        let issues = current.problems(for: group.questions)
        if let first = issues.first {
            validationError = first
            return
        }
        validationError = nil
        let answers = current.answers(for: group.questions)
        Task {
            sending = true
            defer { sending = false }
            _ = await model.answerWorkerQuestion(group, answers: answers)
        }
    }
}

/// Lead P4: read-only historical worker dialogue for one task (nested inside its task card).
/// History alone never reopens input; shows questions, Lead evidence, peer confirmation/veto, and answers.
struct WorkerDialogueHistoryView: View {
    let items: [CoreIPC.WorkerDialogueItem]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text("Trao đổi làm rõ của worker (chỉ đọc)").font(.callout).bold()
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Metrics.xs) {
                        Text(label(for: item)).bold()
                        Text("lượt #\(item.turnId)").monospaced().foregroundStyle(Palette.secondaryText)
                    }
                    if let questions = item.questions {
                        ForEach(questions) { q in
                            QuestionSummary(question: q)
                        }
                    }
                    if let answers = item.answers {
                        ForEach(answers, id: \.id) { ans in
                            let summary = ans.text ?? (ans.selected ?? []).joined(separator: ", ")
                            if !summary.isEmpty {
                                Text("→ \(summary)").textSelection(.enabled)
                            }
                        }
                    }
                }
                .font(.callout)
                .padding(.leading, Metrics.sm)
            }
        }
    }

    private func label(for item: CoreIPC.WorkerDialogueItem) -> String {
        switch item.kind {
        case "worker_question": return "\(item.agent) hỏi làm rõ"
        case "worker_peer_checked":
            let peer = item.peer ?? item.agent
            return item.confirmed == true ? "Đồng đội \(peer) xác nhận dẫn chứng" : "Đồng đội \(peer) phủ quyết dẫn chứng"
        case "worker_lead_answer": return "Lead (\(item.agent)) trả lời bằng dẫn chứng mục tiêu"
        case "worker_escalated": return "Chuyển cho bạn trả lời (\(item.executor ?? item.agent))"
        case "worker_answer": return "Bạn đã trả lời"
        default: return item.kind
        }
    }
}
