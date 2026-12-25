import AppKit
import OmniCore
import SwiftUI

/// Words of a conversation that can go to one CLI or to a team. "Lead" appears only with a team.
enum ConversationText {
    /// The versions where another CLI took the talk over, with the line that says so.
    static func changes(in talk: [CoreIPC.DiscoveryEntry]) -> [Int64: String] {
        var changes: [Int64: String] = [:]
        var last: Runtime?
        // A failed or cancelled turn never hands the conversation to its CLI.
        for entry in talk where entry.state == "done" || entry.isPending {
            guard entry.op == "discovery_send" || entry.op == "design_propose", let writer = entry.writer?.provider else { continue }
            if let last, last != writer { changes[entry.version] = "Từ đây \(DiscoveryText.provider(writer)) trả lời" }
            last = writer
        }
        return changes
    }

    /// Quiet lines under a reply that is not all the CLI wrote.
    static func notes(_ entry: CoreIPC.DiscoveryEntry) -> [String] {
        var notes: [String] = []
        if entry.isCut { notes.append("Câu trả lời quá dài nên Omni chỉ giữ 128 KiB đầu.") }
        if entry.maskedBlocks > 0 { notes.append("Omni đã ẩn \(entry.maskedBlocks) đoạn có thể chứa mật khẩu hoặc khóa.") }
        return notes
    }

    static let goOn = "Viết tiếp từ chỗ bị ngắt."

    static func prompt(_ destination: DiscoverySession.Destination, lead: Runtime) -> String {
        destination == .team ? "Mô tả việc cần đội làm" : "Nhắn cho \(DiscoveryText.provider(lead))"
    }

    static func hint(_ destination: DiscoverySession.Destination, lead: Runtime, hasDraft: Bool, offersTeam: Bool) -> String {
        switch destination {
        case .team:
            "\(DiscoveryText.provider(lead)) \(hasDraft ? "soạn lại" : "soạn") bản giao việc để bạn xem trước. Đội chỉ bắt đầu khi bạn bấm Giao cho đội."
        case .chat:
            offersTeam ? "Trò chuyện không sửa tệp nào. Chọn Đội làm khi muốn giao việc." : "Trò chuyện không sửa tệp nào cho đến khi bạn giao việc."
        }
    }

    /// Why the choice between chat and team cannot change now.
    static func destinationIsFixed(isPending: Bool, activeRun: Int64?) -> String? {
        isPending ? "Đợi câu trả lời xong rồi đổi." : activeRun.map { "Đội đang làm run #\($0). Đợi xong rồi giao việc tiếp." }
    }

    static func handover(to lead: Runtime, hasNote: Bool) -> String {
        "\(DiscoveryText.provider(lead)) sẽ nhận \(hasNote ? "bản ghi nhớ và " : "")các lượt gần nhất của cuộc trò chuyện."
    }
}

/// A reply of any length. A long one is laid out in blocks, so while it grows only its last block costs work.
struct ReplyText: View {
    let text: String

    /// A short reply stays one text, so all of it can be selected at once.
    nonisolated static let wholeBytes = 4_000
    /// Laying a text out costs far more than twice as much for twice the length: a 120 KB reply took 6 seconds
    /// in 12 KB blocks and well under one in these.
    nonisolated static let blockBytes = 1_000

    /// The text cut between lines. One very long line stays whole.
    nonisolated static func blocks(_ text: String) -> [String] {
        guard text.utf8.count > wholeBytes else { return [text] }
        var blocks: [String] = [], current: [Substring] = [], bytes = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if !current.isEmpty, bytes + line.utf8.count + 1 > blockBytes {
                blocks.append(current.joined(separator: "\n"))
                current = []
                bytes = 0
            }
            current.append(line)
            bytes += line.utf8.count + 1
        }
        blocks.append(current.joined(separator: "\n"))
        return blocks
    }

    /// Core saves its mark for a hidden block in English, because the CLI reads it back.
    nonisolated static func shown(_ text: String) -> String {
        text.replacingOccurrences(of: "[Omni: block hidden, possible credential]", with: "[Omni đã ẩn đoạn này]")
    }

    var body: some View {
        let text = Self.shown(text), blocks = Self.blocks(text)
        if blocks.count == 1 {
            Text(text).textSelection(.enabled)
        } else {
            // Not lazy: guessed heights moved the page by thousands of points while a reply was being written.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    // An empty line at the edge of a block keeps its height.
                    Text(block.isEmpty ? " " : block).textSelection(.enabled)
                }
            }
        }
    }
}

/// Selecting stops at the edge of a block, so a long reply can be copied as a whole.
struct CopyReplyButton: View {
    let text: String

    var body: some View {
        Button("Chép cả câu trả lời", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        .buttonStyle(.link)
        .font(.callout)
    }
}

/// A quiet line across the talk.
struct TalkDivider: View {
    let title: String

    var body: some View {
        HStack(spacing: Metrics.md) {
            VStack { Divider() }
            Text(title).font(.caption).foregroundStyle(Palette.secondaryText).fixedSize()
            VStack { Divider() }
        }
        .frame(maxWidth: Metrics.contentMaxWidth)
        .accessibilityElement(children: .combine)
    }
}

/// What the CLI is told about the older part of a long conversation. The person reads, changes or removes it.
struct ThreadNoteSheet: View {
    let session: DiscoverySession
    let note: CoreIPC.ThreadNote?
    let canEdit: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var isSaving = false

    init(session: DiscoverySession, note: CoreIPC.ThreadNote?, canEdit: Bool) {
        self.session = session
        self.note = note
        self.canEdit = canEdit
        _text = State(initialValue: note?.text ?? "")
    }

    private var bytes: Int { text.utf8.count }
    private var fits: Bool { bytes <= CoreIPC.ThreadNote.maxBytes }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Ghi nhớ").font(.headline)
            Text("CLI tự ghi khi cuộc trò chuyện dài, để các lượt sau không mất mục tiêu và quyết định. Chỉ CLI đang trò chuyện nhận nó; đội thì không.")
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 180)
                .scrollContentBackground(.hidden)
                .padding(Metrics.sm)
                .background(.quaternary, in: .rect(cornerRadius: Metrics.rowRadius))
                .disabled(!canEdit || isSaving)
                .accessibilityLabel("Ghi nhớ")
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Chưa có ghi nhớ.").foregroundStyle(Palette.secondaryText).padding(Metrics.lg).allowsHitTesting(false)
                    }
                }
            if let problem = session.problem {
                Text(problem).font(.callout).foregroundStyle(Tone.error.text)
            } else if !fits {
                Text("Dài tối đa \(CoreIPC.ThreadNote.maxBytes) byte, hiện \(bytes).").font(.callout).foregroundStyle(Tone.error.text)
            } else if !canEdit {
                Text("Chưa sửa được lúc này.").font(.callout).foregroundStyle(Palette.secondaryText)
            }
            HStack {
                if note != nil { Button("Xóa ghi nhớ", role: .destructive) { save("") }.disabled(!canEdit || isSaving) }
                Spacer()
                Button("Đóng", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Lưu") { save(text) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canEdit || isSaving || !fits || text == (note?.text ?? ""))
            }
        }
        .padding(Metrics.contentPadding)
        .frame(width: 480)
    }

    private func save(_ text: String) {
        isSaving = true
        Task {
            if await session.saveNote(text) { dismiss() }
            isSaving = false
        }
    }
}
