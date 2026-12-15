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
    private static let otherTag = "\u{1}other"

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(question.required ? question.label : "\(question.label) (không bắt buộc)")
                .accessibilityAddTraits(.isHeader)
            switch question.type {
            case "single": single
            case "multiple": multiple
            default:
                TextField("Câu trả lời", text: text(\.text), axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(question.label)
            }
        }
        .disabled(disabled)
    }

    private var single: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Picker(question.label, selection: singleSelection) {
                ForEach(question.choices ?? []) { choice in
                    Text(Self.title(choice)).tag(choice.id)
                }
                if question.allowOther == true { Text("Khác").tag(Self.otherTag) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityLabel(question.label)
            if question.allowOther == true, draft.other[question.id] != nil {
                otherField
            }
        }
    }

    private var multiple: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            ForEach(question.choices ?? []) { choice in
                Toggle(Self.title(choice), isOn: checked(choice.id)).toggleStyle(.checkbox)
            }
            if question.allowOther == true {
                Toggle("Khác", isOn: otherChecked).toggleStyle(.checkbox)
                if draft.other[question.id] != nil { otherField }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(question.label)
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
