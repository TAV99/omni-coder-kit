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
struct DiscoveryComposer: View {
    @Bindable var session: DiscoverySession
    let canSendCommands: Bool
    @FocusState private var isFocused: Bool
    @State private var selection: TextSelection?
    /// The tester reopened the box while the thread has no use for it.
    @State private var reopened = false

    private var bytes: Int { session.draft.utf8.count }
    private var fits: Bool { RustCoreClient.fitsDiscoveryText(session.draft) }
    private var textEnabled: Bool { session.canSendText && canSendCommands }
    private var overLimit: Bool { bytes > CoreIPC.maxDiscoveryTextBytes }
    private var isBlank: Bool { session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canSend: Bool { textEnabled && fits && !isBlank }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            if let outstanding = session.outstanding, case .text = outstanding.payload {
                DiscoveryOutstandingBar(session: session, outstanding: outstanding, canSendCommands: canSendCommands)
            }

            if session.isPending {
                HStack(spacing: Metrics.sm) {
                    ProgressView().controlSize(.small)
                    Text("Lead đang xử lý lượt v\(session.lastReadVersion)…")
                        .font(.callout)
                        .foregroundStyle(Tone.active.text)
                }
            }

            if let resting {
                restingRow(resting)
            } else {
                if session.snapshot?.approved == true {
                    Label("Tin mới sẽ bỏ thiết kế đã duyệt và đội đã xem trước; Lead soạn lại thiết kế từ đầu.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(Tone.attention.text)
                }
                box
            }

            if resting == nil, let hint = statusHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(overLimit ? Tone.error.text : Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: Metrics.contentMaxWidth)
        .padding(.horizontal, Metrics.contentPadding)
        .padding(.top, Metrics.sm)
        .padding(.bottom, Metrics.lg)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .focusedSceneValue(\.focusLead, FocusLeadAction { isFocused = true })
        .onChange(of: session.focusRecoveryToken) { _, _ in
            if textEnabled { isFocused = true }
        }
        .onChange(of: session.snapshot?.thread) { _, _ in reopened = false }
    }

    /// Why the box is folded away, or nil while the thread takes messages. A draft, a running
    /// turn or an uncertain send always keeps the box open.
    private var resting: Resting? {
        guard let snapshot = session.snapshot, !session.isPending, session.outstanding == nil,
              session.draft.isEmpty else { return nil }
        if session.isReadOnly { return .readOnly }
        if session.activeQuestions != nil { return .questions }
        if snapshot.approved && !reopened { return .approved }
        return nil
    }

    private enum Resting {
        case readOnly, questions, approved

        var text: String {
            switch self {
            case .readOnly: "Hội thoại chỉ đọc."
            case .questions: "Lead đang hỏi. Trả lời các câu hỏi phía trên để tiếp tục."
            case .approved: "Thiết kế đã duyệt. Bước tiếp theo nằm ở mục Chọn đội phía trên."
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
            if resting == .approved {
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
                Text("Trao đổi mục tiêu với AI Lead trước khi tạo run")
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
                if let snapshot = session.snapshot {
                    Label(DiscoveryText.leadLine(snapshot.leadRequirement),
                          systemImage: "sparkle")
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText)
                        .help("Mỗi tin gửi chạy 1 lượt gọi CLI Lead. Chưa tạo run hay gọi worker.")
                }
                Spacer()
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
                    .help(session.isCancelling ? "Đang hủy…" : "Hủy lượt Lead đang chạy")
                    .accessibilityLabel("Hủy lượt")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(canSend ? Color.accentColor : Palette.secondaryText.opacity(0.35), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Gửi (↩). Xuống dòng: ⇧↩. Tối đa 8.192 byte UTF-8.")
                    .accessibilityLabel(session.isSending ? "Đang gửi" : "Gửi")
                }
            }
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.top, Metrics.lg)
        .padding(.bottom, Metrics.sm)
        .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: Metrics.groupRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.groupRadius)
                .strokeBorder(isFocused ? Color.accentColor.opacity(0.5) : Palette.secondaryText.opacity(0.25))
        }
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .contentShape(.rect)
        .onTapGesture { if textEnabled { isFocused = true } }
        .opacity(textEnabled || session.isPending ? 1 : 0.7)
    }

    private var prompt: String {
        session.snapshot?.design == nil ? "Mô tả mục tiêu cho AI Lead…" : "Nhắn tiếp cho AI Lead…"
    }

    private var statusHint: String? {
        if overLimit {
            return "Vượt giới hạn \(CoreIPC.maxDiscoveryTextBytes) byte UTF-8. Rút gọn nội dung trước khi gửi."
        }
        if session.snapshot == nil {
            return "Mở hoặc chọn một hội thoại với CLI Lead để bắt đầu."
        }
        if session.isReadOnly {
            return "Hội thoại đang ở chế độ chỉ đọc nên không thể gửi thêm tin."
        }
        if session.activeQuestions != nil {
            return "Trả lời nhóm câu hỏi phía trên để tiếp tục. Không gửi tin nhắn rời khi Lead đang hỏi."
        }
        if session.outstanding != nil {
            return "Xử lý lượt gửi chưa rõ kết quả trước khi gửi tin mới."
        }
        if !canSendCommands {
            return "Chưa kết nối Core. Bản nháp của bạn vẫn được giữ."
        }
        return nil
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
        Task { _ = await session.sendText() }
    }
}

/// Explicit receipt recovery bar for an uncertain discovery send or answer.
struct DiscoveryOutstandingBar: View {
    let session: DiscoverySession
    let outstanding: DiscoveryOutstanding
    let canSendCommands: Bool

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
                Button("Gửi lại đúng nội dung cũ") { Task { _ = await session.retryOutstanding() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isSending || !canSendCommands)
            }
        }
        .font(.callout)
        .padding(Metrics.sm)
        .background(Tone.attention.mark.opacity(0.08), in: .rect(cornerRadius: Metrics.rowRadius))
    }
}
