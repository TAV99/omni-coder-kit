import OmniCore
import SwiftUI

/// Message to the AI Lead in a legacy or mock run. It waits for the Lead's next turn;
/// it never redirects a running one.
struct LeadComposer: View {
    let model: AppModel
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: Metrics.md) {
                Text("AI Lead").font(.callout).foregroundStyle(Palette.secondaryText)
                TextField("Nhắn cho lượt tiếp theo (⌘L)", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onSubmit(send)
                Button("Gửi", action: send)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || text.utf8.count > 2048 || model.canSendCommands == false)
            }
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.vertical, Metrics.xl)
            if model.store.desktop?.chatOpen == false {
                Text("Hộp thư Lead đã đóng: run đã kết thúc hoặc đã gửi đủ 32 tin.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Metrics.contentPadding)
                    .padding(.bottom, Metrics.md)
            }
        }
        .disabled(model.store.desktop?.chatOpen == false || !model.canSendCommands)
        .background(.bar)
        .focusedSceneValue(\.focusLead, FocusLeadAction { isFocused = true })
    }

    private func send() {
        let message = text.trimmingCharacters(in: .whitespaces)
        guard message.isEmpty == false else { return }
        text = ""
        Task { await model.sendLeadMessage(message) }
    }
}

/// Pre-run Lead discovery composer (Lead P2): one distinct pre-run destination, multiline draft
/// preserved across reconnects, 8,192 UTF-8 byte enforcement, explicit receipt recovery and cancel.
struct DiscoveryComposer<Setup: View>: View {
    @Bindable var session: DiscoverySession
    let canSendCommands: Bool
    /// The run handed over from here has ended, so the next message starts the next piece of work.
    var isRunOver = false
    /// Opens the note, when part of the talk no longer reaches the CLI.
    var openNote: (() -> Void)?
    /// Where the message goes: the project of a new conversation, chat or team, and the CLI.
    @ViewBuilder var setup: Setup
    @Environment(\.chatColumnWidth) private var column
    @FocusState private var isFocused: Bool
    @State private var selection: TextSelection?
    /// The tester reopened the box while the thread has no use for it.
    @State private var reopened = false
    @State private var asksToRead = false

    private var bytes: Int { session.draft.utf8.count }
    private var fits: Bool { RustCoreClient.fitsDiscoveryText(session.draft) }
    private var startsNew: Bool { session.threadID == nil }
    private var textEnabled: Bool { (startsNew ? session.canStartConversation : session.canSendText) && canSendCommands }
    private var overLimit: Bool { bytes > CoreIPC.maxDiscoveryTextBytes }
    private var isBlank: Bool { session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canSend: Bool { textEnabled && fits && !isBlank }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let outstanding = session.outstanding, isMessage(outstanding.payload) {
                DiscoveryOutstandingBar(session: session, outstanding: outstanding, canSendCommands: canSendCommands)
            }

            if let resting {
                restingRow(resting)
            } else {
                if !session.supportsDirectChat, session.snapshot?.approved == true, session.snapshot?.runId == nil {
                    Label("Tin mới sẽ bỏ thiết kế đã duyệt và đội đã xem trước; Lead soạn lại thiết kế từ đầu.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(Tone.attention.text)
                }
                box
            }

            if resting == nil, session.bringsInAnotherCLI, !session.isPending {
                quietRow(ConversationText.handover(to: session.nextLead.provider, hasNote: session.supportsThreadNote), action: "Dùng lại CLI cũ") {
                    if let snapshot = session.snapshot { session.pick(snapshot.leadRequirement) }
                }
            } else if resting == nil, !session.isPending, let openNote, session.snapshot?.nextContext?.dropped == true {
                quietRow("Một số lượt cũ không còn được gửi cho CLI.", action: "Xem ghi nhớ", perform: openNote)
            }

            if resting == nil, let hint = statusHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(overLimit ? Tone.error.text : Palette.secondaryText)
                    // Unlimited wrapping would ask for more height than the window has.
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: column)
        .padding(.horizontal, Metrics.contentPadding)
        .padding(.top, Metrics.sm)
        .padding(.bottom, Metrics.lg)
        .frame(maxWidth: .infinity)
        .background { if !startsNew { Rectangle().fill(.bar) } }
        .focusedSceneValue(\.focusLead, FocusLeadAction { isFocused = true })
        .onAppear { if startsNew { isFocused = true } }
        .onChange(of: session.focusRecoveryToken) { _, _ in
            if textEnabled { isFocused = true }
        }
        .onChange(of: session.snapshot?.thread) { _, _ in reopened = false }
        .readQuestion(isPresented: $asksToRead, session: session, send: deliver)
    }

    /// Why the box is folded away, or nil while the thread takes messages. A draft, a running
    /// turn or an uncertain send always keeps the box open.
    private var resting: Resting? {
        guard let snapshot = session.snapshot, !session.isPending, session.outstanding == nil,
              session.draft.isEmpty else { return nil }
        if session.isReadOnly { return .readOnly }
        if session.activeQuestions != nil { return .questions }
        // A plain message leaves the hand-over text alone, so the box can stay open beside it.
        if session.supportsDirectChat { return nil }
        if snapshot.approved && !reopened && !(isRunOver && snapshot.runId != nil) { return snapshot.runId == nil ? .approved : .handedOver }
        return nil
    }

    /// The card has its own bar for the steps of a hand-over.
    private func isMessage(_ payload: DiscoveryOutstanding.Payload) -> Bool {
        switch payload {
        case .text, .threadNote: true
        default: false
        }
    }

    private enum Resting {
        case readOnly, questions, approved, handedOver

        var text: String {
            switch self {
            case .readOnly: "Hội thoại chỉ đọc."
            case .questions: "Trả lời các câu hỏi phía trên để tiếp tục."
            case .approved: "Bản giao việc đã duyệt. Bấm Giao cho đội ở thẻ phía trên để đội bắt đầu."
            case .handedOver: "Đã giao việc cho đội. Bạn vẫn có thể nhắn thêm cho Lead."
            }
        }
    }

    private func restingRow(_ resting: Resting) -> some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "bubble.left.and.bubble.right").foregroundStyle(Palette.secondaryText)
            Text(resting.text)
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
            Spacer()
            if resting == .approved || resting == .handedOver {
                Button("Nhắn thêm cho Lead…") {
                    reopened = true
                    isFocused = true
                }
                .disabled(!textEnabled)
            }
        }
        .padding(.vertical, Metrics.xs)
    }

    /// The message box: grows with the draft up to about twelve lines, then scrolls.
    private var box: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            TextField(text: $session.draft, selection: $selection, prompt: Text(prompt), axis: .vertical) {
                Text(prompt)
            }
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(2...12)
            .focused($isFocused)
            .onSubmit(send)
            // Return sends (onSubmit); Shift-Return and Option-Return start a new line.
            .onKeyPress(.return, phases: .down) { press in
                guard press.modifiers.contains(.shift) || press.modifiers.contains(.option) else { return .ignored }
                insertNewline()
                return .handled
            }
            .disabled(!textEnabled)

            HStack(alignment: .center, spacing: Metrics.sm) {
                // The split view sizes the window by ideal widths, which long names would push out.
                setup.frame(minWidth: 0, idealWidth: 240, maxWidth: .infinity)
                if bytes > CoreIPC.maxDiscoveryTextBytes * 3 / 4 || overLimit {
                    Text("\(bytes)/\(CoreIPC.maxDiscoveryTextBytes) byte")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(overLimit ? Tone.error.text : Palette.secondaryText)
                }
                if session.isPending {
                    Button {
                        Task { await session.cancelPending() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 28, height: 28)
                            .background(Palette.secondaryText.opacity(0.25), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .disabled(!session.canCancelPending || !canSendCommands)
                    .help(session.isCancelling ? "Đang hủy…" : "Dừng câu trả lời đang chạy")
                    .accessibilityLabel("Hủy lượt")
                } else {
                    SendButton(isEnabled: canSend, action: send)
                        .help("Gửi (↩). Xuống dòng: ⇧↩. Tối đa 8.192 byte UTF-8.")
                        .accessibilityLabel(session.isSending ? "Đang gửi" : "Gửi")
                }
            }
        }
        .composerBox(isFocused: isFocused)
        .onTapGesture { if textEnabled { isFocused = true } }
        .opacity(textEnabled || session.isPending ? 1 : 0.7)
    }

    private var prompt: String { ConversationText.prompt(session.destination, lead: session.nextLead.provider) }

    private func quietRow(_ text: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Text(text).foregroundStyle(Palette.secondaryText).lineLimit(2)
            Button(action, action: perform).buttonStyle(.link)
        }
        .font(.caption)
    }

    private var statusHint: String? {
        if overLimit {
            return "Vượt giới hạn \(CoreIPC.maxDiscoveryTextBytes) byte UTF-8. Rút gọn nội dung trước khi gửi."
        }
        if session.isReadOnly {
            return "Hội thoại đang ở chế độ chỉ đọc nên không thể gửi thêm tin."
        }
        if session.activeQuestions != nil {
            return "Trả lời nhóm câu hỏi phía trên để tiếp tục."
        }
        if session.outstanding != nil {
            return "Xử lý lượt gửi chưa rõ kết quả trước khi gửi tin mới."
        }
        if !canSendCommands {
            return "Chưa kết nối Core. Bản nháp của bạn vẫn được giữ."
        }
        return ConversationText.hint(session.destination, lead: session.nextLead.provider, hasDraft: session.snapshot?.design != nil,
                                     offersTeam: session.offersDestination)
    }

    /// Puts a line break at the caret, replacing any selected text.
    private func insertNewline() {
        let text = session.draft
        var range = text.endIndex..<text.endIndex
        if case let .selection(current)? = selection?.indices,
           current.lowerBound >= text.startIndex, current.upperBound <= text.endIndex {
            range = current
        }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        session.draft = text.replacingCharacters(in: range, with: "\n")
        let caret = session.draft.index(session.draft.startIndex, offsetBy: offset + 1)
        selection = TextSelection(insertionPoint: caret)
    }

    private func send() {
        guard canSend else { return }
        guard session.supportsProjectRead, session.projectRead?.needsAnswer(for: session.nextLead.provider) != false else { deliver(); return }
        Task { if await session.needsReadAnswer() { asksToRead = true } else { deliver() } }
    }

    private func deliver() {
        guard canSend else { return }
        Task { _ = startsNew ? await session.startConversation() : await session.send() }
    }
}

extension DiscoveryComposer where Setup == EmptyView {
    init(session: DiscoverySession, canSendCommands: Bool, isRunOver: Bool = false) {
        self.init(session: session, canSendCommands: canSendCommands, isRunOver: isRunOver) { EmptyView() }
    }
}

/// Explicit receipt recovery bar for an uncertain discovery send or answer.
struct DiscoveryOutstandingBar: View {
    let session: DiscoverySession
    let outstanding: DiscoveryOutstanding
    let canSendCommands: Bool
    /// Nil sends the saved request again. A plan start also has a run to open.
    var retry: (() async -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Label(
                outstanding.problem ?? "Đang gửi yêu cầu tới Core…",
                systemImage: outstanding.problem == nil ? "arrow.up.circle" : "questionmark.circle"
            )
            .foregroundStyle((outstanding.problem == nil ? Tone.active : Tone.attention).text)
            Spacer()
            if outstanding.problem != nil {
                Button("Làm mới") { Task { _ = await session.refresh() } }
                    .disabled(session.isSending || !canSendCommands)
                Button("Bỏ yêu cầu chưa rõ") { session.discardOutstanding() }
                Button("Gửi lại đúng nội dung cũ") {
                    Task { if let retry { await retry() } else { _ = await session.retryOutstanding() } }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isSending || !canSendCommands)
            }
        }
        .font(.callout)
        .padding(Metrics.sm)
        .background(Tone.attention.mark.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
    }
}
