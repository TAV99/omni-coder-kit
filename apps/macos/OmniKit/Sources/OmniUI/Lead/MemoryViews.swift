import OmniCore
import SwiftUI

/// P14: reviewed notes of the open project. Nothing is learned automatically; every change is explicit.
struct ProjectNotesView: View {
    let workspace: WorkspaceModel
    let memory: ProjectMemory
    @State private var editing: NoteEditing?
    @State private var forgetting: CoreIPC.Note?

    var body: some View {
        List {
            Section {
                Text("Ghi chú là văn bản bạn đã xem lại cho dự án \(workspace.projectName). Mỗi run mới bạn tự chọn phiên bản nào Lead được đọc; worker, reviewer và công cụ không nhận ghi chú. Đừng lưu bí mật: Core lưu văn bản thường và Lead có thể gửi nó cho nhà cung cấp.")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            if let pending = memory.pending {
                Section { PendingNoteRow(memory: memory, pending: pending) }
            }
            if let problem = memory.problem {
                Section { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(Tone.error.text) }
            }
            Section("\(memory.notes.count)\(memory.hasMore ? "+" : "") ghi chú") {
                if memory.loaded && memory.notes.isEmpty {
                    Text("Chưa có ghi chú nào.").foregroundStyle(Palette.secondaryText)
                }
                ForEach(memory.notes) { note in
                    NoteRow(note: note, openRun: { id in Task { await workspace.open(run: id) } },
                            edit: { editing = NoteEditing(note: note, body: note.body, origin: note.originRun) },
                            forget: { forgetting = note })
                        .disabled(memory.pending != nil)
                }
                if memory.hasMore {
                    Button("Tải thêm") { Task { await memory.loadMore() } }
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button("Ghi chú mới", systemImage: "square.and.pencil") { editing = NoteEditing(note: nil, body: "", origin: nil) }
                    .disabled(memory.pending != nil || !workspace.model.canSendCommands)
            }
            ToolbarItem {
                Button("Làm mới", systemImage: "arrow.clockwise") { Task { await memory.refresh() } }
            }
        }
        .task(id: memory.project) { await memory.refresh() }
        .sheet(item: $editing) { item in
            NoteEditor(memory: memory, editing: item)
        }
        .confirmationDialog("Quên ghi chú #\(forgetting?.id ?? 0)?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { note in
            Button("Quên phiên bản \(note.version)", role: .destructive) { Task { await memory.forget(note) } }
        } message: { _ in
            Text(NoteText.forgetWarning)
        }
    }
}

enum NoteText {
    static let forgetWarning = "Core xoá bản đã lưu. Việc này không rút lại được các hội thoại trước, lời nhắc đã gửi cho nhà cung cấp, bản sao lưu hay bản sao khác. Run đã chọn ghi chú này sẽ bị chặn ở lượt Lead tiếp theo."

    static func updated(_ note: CoreIPC.Note) -> String {
        "#\(note.id) · phiên bản \(note.version) · \(note.updatedAt.formatted(date: .abbreviated, time: .shortened)) · \(note.body.utf8.count) byte"
    }
}

/// A draft in the editor. The text survives a stale-version refusal.
struct NoteEditing: Identifiable {
    var note: CoreIPC.Note?
    var body: String
    var origin: Int64?
    var id: String { note.map { "\($0.id)-\($0.version)" } ?? "new" }
}

struct NoteRow: View {
    let note: CoreIPC.Note
    let openRun: (Int64) -> Void
    let edit: () -> Void
    let forget: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(note.body).textSelection(.enabled).lineLimit(6)
            HStack(spacing: Metrics.md) {
                Text(NoteText.updated(note)).monospacedDigit()
                if let origin = note.originRun {
                    Button("Từ run #\(origin)") { openRun(origin) }.buttonStyle(.link)
                }
                Spacer()
                Button("Sửa…", action: edit)
                Button("Quên…", role: .destructive, action: forget)
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ghi chú \(note.id), phiên bản \(note.version)")
    }
}

/// An unknown save or forget. Resend uses the saved key and exact payload.
struct PendingNoteRow: View {
    let memory: ProjectMemory
    let pending: PendingNoteCommand

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Label(pending.problem ?? "Đang gửi…", systemImage: pending.problem == nil ? "arrow.up.circle" : "questionmark.circle")
                .foregroundStyle((pending.problem == nil ? Tone.active : Tone.attention).text)
            Spacer()
            if pending.problem != nil {
                Button("Bỏ") { memory.discardPending() }
                Button(pending.kind == .forget ? "Gửi lại: quên #\(pending.id ?? 0)" : "Gửi lại") { Task { await memory.resend() } }
            }
        }
        .font(.callout)
    }
}

/// Explicit Save for reviewed text, with a byte counter and a credential warning.
struct NoteEditor: View {
    let memory: ProjectMemory
    @State var editing: NoteEditing
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false

    private var bytes: Int { editing.body.utf8.count }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text(editing.note.map { "Sửa ghi chú #\($0.id) · phiên bản \($0.version)" } ?? "Ghi chú mới").font(.title3.bold())
            Text("Chỉ lưu điều đã được xác nhận. Lưu là thao tác riêng; app không tự lưu kết quả của model.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            TextEditor(text: $editing.body)
                .font(.body)
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Palette.secondaryText.opacity(0.3)))
                .accessibilityLabel("Nội dung ghi chú")
            HStack(alignment: .firstTextBaseline) {
                if let warning = MemoryText.credentialWarning(editing.body) {
                    Label(warning, systemImage: "key.slash").foregroundStyle(Tone.attention.text)
                }
                Spacer()
                Text("\(bytes)/\(CoreIPC.maxNoteBytes) byte")
                    .monospacedDigit()
                    .foregroundStyle(bytes > CoreIPC.maxNoteBytes ? Tone.error.text : Palette.secondaryText)
                    .accessibilityLabel("\(bytes) trên \(CoreIPC.maxNoteBytes) byte")
            }
            .font(.callout)
            if let origin = editing.origin {
                Toggle("Giữ liên kết tới run #\(origin)", isOn: Binding(
                    get: { editing.origin != nil }, set: { if !$0 { editing.origin = nil } }))
            }
            if let problem = memory.problem {
                Label(problem, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(Tone.error.text)
            }
            if let pending = memory.pending { PendingNoteRow(memory: memory, pending: pending) }
            HStack {
                Button("Hủy") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let note = editing.note, let current = memory.notes.first(where: { $0.id == note.id }), current.version != note.version {
                    Button("Dùng phiên bản \(current.version) làm gốc") {
                        editing.note = current
                    }
                    .help("Ghi chú đã đổi ở nơi khác. Đối chiếu nội dung rồi lưu lại trên phiên bản mới; bản nháp của bạn giữ nguyên.")
                }
                Button("Lưu") { save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(saving || memory.pending != nil || !RustCoreClient.fitsNote(editing.body))
            }
        }
        .padding(Metrics.xl)
        .frame(width: 560)
        .onAppear { memory.problem = nil }
    }

    private func save() {
        saving = true
        Task {
            if await memory.save(editing.body, originRun: editing.origin, editing: editing.note) != nil { dismiss() }
            saving = false
        }
    }
}

/// The new-run selection: empty by default, up to eight exact versions in priority order.
struct NoteSelectionSection: View {
    let memory: ProjectMemory
    @Binding var selection: [CoreIPC.NoteRef]
    let mode: DesktopMode

    var body: some View {
        Section {
            if selection.isEmpty {
                Text("Lead không đọc ghi chú nào trong run này.").foregroundStyle(Palette.secondaryText)
            }
            ForEach(Array(selection.enumerated()), id: \.element) { index, ref in
                HStack {
                    Text("\(index + 1).").monospacedDigit().foregroundStyle(Palette.secondaryText)
                    Text(title(ref)).lineLimit(1)
                    Spacer()
                    Button("Lên", systemImage: "chevron.up") { selection.swapAt(index, index - 1) }
                        .labelStyle(.iconOnly).disabled(index == 0)
                    Button("Xuống", systemImage: "chevron.down") { selection.swapAt(index, index + 1) }
                        .labelStyle(.iconOnly).disabled(index == selection.count - 1)
                    Button("Bỏ", systemImage: "minus.circle") { selection.remove(at: index) }
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Ưu tiên \(index + 1): ghi chú \(ref.id) phiên bản \(ref.version)")
            }
            Menu("Thêm ghi chú") {
                ForEach(memory.notes.filter { note in !selection.contains { $0.id == note.id } }) { note in
                    Button("#\(note.id) v\(note.version) · \(note.body.prefix(60))") { selection.append(note.ref) }
                }
                if memory.hasMore { Button("Tải thêm…") { Task { await memory.loadMore() } } }
            }
            .disabled(mode == .rehearse || selection.count >= CoreIPC.maxLeadNotes || memory.notes.isEmpty)
        } header: {
            Text("Ghi chú cho Lead")
        } footer: {
            Text(mode == .rehearse
                 ? "Diễn tập không gửi ghi chú."
                 : "Chỉ Lead nhận đúng các phiên bản này, theo thứ tự ưu tiên, tối đa \(CoreIPC.maxLeadNotes). Sửa hay quên một ghi chú đã chọn sẽ chặn lượt Lead tiếp theo của run.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
        .task(id: memory.project) { if !memory.loaded { await memory.refresh() } }
    }

    private func title(_ ref: CoreIPC.NoteRef) -> String {
        guard let note = memory.notes.first(where: { $0.id == ref.id }) else { return "#\(ref.id) v\(ref.version)" }
        let stale = note.version != ref.version || note.digest != ref.digest ? " (đã có phiên bản \(note.version))" : ""
        return "#\(ref.id) v\(ref.version)\(stale) · \(note.body.prefix(60))"
    }
}

/// The latest attempted Lead prompt, as bytes and IDs. Never the prompt itself.
struct ContextBudgetSection: View {
    let budget: CoreIPC.ContextBudget?
    let selected: [CoreIPC.NoteRef]
    var newRun: () -> Void = {}

    var body: some View {
        if let budget {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Ngữ cảnh của Lead").bold()
                LabeledContent("Trạng thái") {
                    Text(MemoryText.status(budget.status)).foregroundStyle(tone(budget.status).text)
                }
                Text(MemoryText.explanation(budget.status)).font(.callout).foregroundStyle(Palette.secondaryText)
                if let prompt = budget.promptBytes, let limit = budget.limitBytes {
                    LabeledContent("Lời nhắc", value: "\(MemoryText.bytes(prompt)) / \(MemoryText.bytes(limit))")
                    if let serialized = budget.serializedBytes, serialized != prompt {
                        LabeledContent("Gửi cho CLI", value: MemoryText.bytes(serialized))
                    }
                }
                ForEach(budget.orderedSections, id: \.name) { section in
                    LabeledContent(MemoryText.section(section.name), value: MemoryText.bytes(section.bytes))
                        .font(.callout)
                }
                if let tokens = budget.estimatedTokens {
                    LabeledContent("Ước lượng", value: "≈ \(tokens) token")
                        .help("Số byte chia 4, làm tròn lên. Nhà cung cấp có thể đếm khác; không phải hạn mức hay chi phí.")
                }
                if let provider = budget.provider { LabeledContent("CLI", value: provider) }
                if let ids = budget.includedNoteIds {
                    LabeledContent("Ghi chú đưa vào", value: ids.isEmpty ? "không" : ids.map { "#\($0)" }.joined(separator: ", "))
                }
                if let ids = budget.includedMessageIds {
                    LabeledContent("Tin nhắn đưa vào", value: ids.isEmpty ? "không" : ids.map { "#\($0)" }.joined(separator: ", "))
                }
                ForEach(Array((budget.omitted ?? []).enumerated()), id: \.offset) { _, omission in
                    Text("Bỏ \(omission.noteId.map { "ghi chú #\($0)" } ?? omission.messageId.map { "tin #\($0)" } ?? "?"): \(MemoryText.omission(omission.reason))")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                }
                LabeledContent("Ghi chú đã chọn", value: selected.isEmpty ? "không" : selected.map { "#\($0.id) v\($0.version)" }.joined(separator: ", "))
                if budget.status == "selection_changed" || budget.status == "mandatory_overflow" {
                    Button("Run mới với lựa chọn mới…", action: newRun)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private func tone(_ status: String) -> Tone {
        switch status {
        case "ready": .evidence
        case "mandatory_overflow", "selection_changed": .attention
        default: .neutral
        }
    }
}

/// Asks the Lead for a draft through ordinary keyed chat. Nothing is saved until you review it.
struct DraftNoteAction: View {
    let model: AppModel
    let thread: ChatThread
    @State private var sending = false

    var body: some View {
        Button("Nháp ghi chú từ hội thoại", systemImage: "note.text.badge.plus") {
            sending = true
            Task {
                await model.sendChat(MemoryText.draftRequest)
                sending = false
            }
        }
        .disabled(!thread.canSend || thread.unsent != nil || sending || !model.canSendCommands)
        .help("Gửi một câu hỏi thường cho Lead (tốn một lượt). Bạn sửa bản nháp rồi mới lưu.")
    }
}
