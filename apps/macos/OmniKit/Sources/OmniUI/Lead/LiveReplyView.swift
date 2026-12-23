import OmniCore
import SwiftUI

/// A turn still being written. It reads the session itself, so each new piece redraws this row and not the thread.
struct LiveReplyView: View {
    let session: DiscoverySession
    let leadName: String

    var body: some View { LiveReply(live: session.live, leadName: leadName) }
}

struct LiveReply: View {
    let live: LiveTurn?
    let leadName: String
    /// The person's own choice for this turn. Nil follows the reply: open while it thinks, folded once it answers.
    @State private var opened: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(leadName).font(.callout).foregroundStyle(Palette.secondaryText)
            if let live, !live.thinking.isEmpty {
                let isThinking = live.phase == .thinking
                ThoughtRow(title: isThinking ? "Đang suy nghĩ…" : LiveText.thought(live.thought?.seconds ?? 1), text: live.thinking,
                           isOpen: Binding { opened ?? isThinking } set: { opened = $0 }, follows: isThinking)
            }
            if let live, !live.text.isEmpty {
                Text(live.text).textSelection(.enabled)
            }
            if let status = LiveText.status(live) {
                HStack(spacing: Metrics.md) {
                    ProgressView().controlSize(.small)
                    Text(status).font(.callout).foregroundStyle(Palette.secondaryText)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// One line that opens the reasoning summary a CLI sent.
struct ThoughtRow: View {
    let title: String
    let text: String
    @Binding var isOpen: Bool
    /// Keeps the newest line in view while more arrives.
    var follows = false

    /// Short enough that the reply stays on screen under it.
    private static let maxHeight: CGFloat = 140

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Button { isOpen.toggle() } label: {
                HStack(spacing: Metrics.xs) {
                    Text(title)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Đang mở" : "Đang đóng")
            if isOpen {
                ScrollView {
                    Text(text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(follows ? .bottom : .top)
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: Self.maxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Metrics.md)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
            }
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
    }
}

/// The reasoning of a finished turn, folded until asked for.
struct FinishedThoughtRow: View {
    let thought: LiveTurn.Thought
    @State private var isOpen = false

    var body: some View {
        ThoughtRow(title: LiveText.thought(thought.seconds), text: thought.text, isOpen: $isOpen)
    }
}

/// Why a turn failed, and what the person can do about it.
struct FailedTurnView: View {
    let entry: CoreIPC.DiscoveryEntry
    let leadName: String
    /// Sends the same message again. Nil when a newer turn followed or the thread takes no message.
    var resend: (() -> Void)?
    var checkCLI: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Label(LiveText.failure(entry, lead: leadName), systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(Tone.error.text)
                .textSelection(.enabled)
            let showsCheck = checkCLI != nil && LiveText.needsCLICheck(entry.failureReason)
            if resend != nil || showsCheck {
                HStack(spacing: Metrics.md) {
                    if let resend { Button("Gửi lại", action: resend) }
                    if showsCheck, let checkCLI { Button("Kiểm tra CLI và model…", action: checkCLI) }
                }
                .controlSize(.small)
            }
        }
    }
}

enum LiveText {
    static func thought(_ seconds: Int) -> String {
        seconds < 60 ? "Đã suy nghĩ \(seconds) giây" : "Đã suy nghĩ \(seconds / 60) phút \(seconds % 60) giây"
    }

    /// Nil while the reasoning or the reply already shows that work goes on.
    static func status(_ live: LiveTurn?) -> String? {
        switch live?.phase {
        case nil, .waiting: "Đang trả lời…"
        case .thinking: nil
        case .reading: "Đang đọc dự án…"
        // Core holds back the first characters until they pass its credential screen.
        case .answering: live?.text.isEmpty == true ? "Đang trả lời…" : nil
        case .complete: live?.text.isEmpty == true ? "Đang lưu câu trả lời…" : nil
        }
    }

    static func needsCLICheck(_ reason: String?) -> Bool {
        ["auth_required", "missing_cli", "model_unavailable", "access_denied", "provider_error"].contains(reason)
    }

    static func failure(_ entry: CoreIPC.DiscoveryEntry, lead: String) -> String {
        let words = switch entry.failureReason {
        case "access_denied": "Nhà cung cấp của \(lead) từ chối quyền truy cập. Tài khoản hoặc gói đang dùng có thể chưa được dùng model này."
        case "overloaded": "Nhà cung cấp của \(lead) đang quá tải hoặc gặp sự cố. Thử lại sau ít phút."
        case "request_rejected": "Nhà cung cấp của \(lead) không nhận yêu cầu này. Thử lại, hoặc rút ngắn tin nhắn."
        default: DiscoveryText.failure(entry.failureReason)
        }
        if let status = entry.failureStatus { return words + " Mã lỗi \(status)." }
        if let code = entry.failureExitCode, code != 0 { return words + " CLI thoát với mã \(code)." }
        return words
    }
}
