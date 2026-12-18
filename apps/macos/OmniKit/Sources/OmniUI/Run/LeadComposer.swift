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

    private var bytes: Int { session.draft.utf8.count }
    private var fits: Bool { RustCoreClient.fitsDiscoveryText(session.draft) }
    private var textEnabled: Bool { session.canSendText && canSendCommands }
    private var overLimit: Bool { bytes > CoreIPC.maxDiscoveryTextBytes }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Divider()
            if let snapshot = session.snapshot {
                HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                    Label(
                        "Trao đổi trước khi tạo run · \(DiscoveryText.provider(snapshot.provider))\(snapshot.model.isEmpty ? "" : " (\(snapshot.model))")",
                        systemImage: "bubble.left.and.bubble.right"
                    )
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    Spacer()
                    Text("Gửi tin chạy 1 lượt gọi CLI · chưa tạo run hay gọi worker")
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText)
                }
                .padding(.horizontal, Metrics.contentPadding)
                .padding(.top, Metrics.xs)
            }

            if let outstanding = session.outstanding, case .text = outstanding.payload {
                DiscoveryOutstandingBar(session: session, outstanding: outstanding, canSendCommands: canSendCommands)
                    .padding(.horizontal, Metrics.contentPadding)
            }

            if session.isPending {
                HStack(spacing: Metrics.md) {
                    ProgressView().controlSize(.small)
                    Text("Lead đang xử lý lượt v\(session.lastReadVersion)…")
                        .font(.callout)
                        .foregroundStyle(Tone.active.text)
                    Spacer()
                    Button(session.isCancelling ? "Đang hủy…" : "Hủy lượt") {
                        Task { await session.cancelPending() }
                    }
                    .disabled(!session.canCancelPending || !canSendCommands)
                }
                .padding(.horizontal, Metrics.contentPadding)
            }

            HStack(alignment: .bottom, spacing: Metrics.md) {
                TextField(
                    "Mô tả mục tiêu cho AI Lead (⌘L) · ↩ gửi, ⌥↩ xuống dòng",
                    text: $session.draft,
                    axis: .vertical
                )
                .lineLimit(1...8)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit(send)
                .disabled(!textEnabled)
                .accessibilityLabel("Trao đổi mục tiêu với AI Lead trước khi tạo run")

                Button(session.isSending ? "Đang gửi…" : "Gửi", action: send)
                    .disabled(!textEnabled || !fits)
                    .help("Gửi 1 lượt gọi CLI Lead (tối đa 8.192 byte UTF-8).")
            }
            .padding(.horizontal, Metrics.contentPadding)

            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                if let hint = statusHint {
                    Text(hint)
                        .foregroundStyle(overLimit ? Tone.error.text : Palette.secondaryText)
                }
                Spacer()
                if bytes > CoreIPC.maxDiscoveryTextBytes * 3 / 4 || overLimit {
                    Text("\(bytes)/\(CoreIPC.maxDiscoveryTextBytes) byte")
                        .monospacedDigit()
                        .foregroundStyle(overLimit ? Tone.error.text : Palette.secondaryText)
                }
            }
            .font(.callout)
            .padding(.horizontal, Metrics.contentPadding)
            .padding(.bottom, Metrics.md)
        }
        .background(.bar)
        .focusedSceneValue(\.focusLead, FocusLeadAction { isFocused = true })
        .onChange(of: session.focusRecoveryToken) { _, _ in
            if textEnabled { isFocused = true }
        }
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

    private func send() {
        guard textEnabled, fits else { return }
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
