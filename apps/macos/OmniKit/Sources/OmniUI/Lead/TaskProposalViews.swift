import OmniCore
import SwiftUI

/// F: the edits one task returned, as Core staged them in a temporary worktree, grouped under its worker card.
/// Statistics come first; source is fetched only when the person opens a file, and only
/// lives in the sheet's state. Review and delivery stay on the merged candidate.
struct TaskProposalSection: View {
    let runID: Int64
    let items: [CoreIPC.TaskWorkspace]
    var receipts: [ArtifactReceiptRow] = []
    let loadDiff: (Int64, String) async -> AppModel.TaskDiffOutcome
    @State private var open: OpenFile?

    struct OpenFile: Identifiable {
        let seq: Int64
        let file: CoreIPC.WorkspaceFile
        let taskID: String
        var id: String { "\(seq)/\(file.path)" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text("Đề xuất của tác vụ").bold()
            Text(items.contains { $0.isolationDigest != nil }
                 ? "Tác vụ chạy trong không gian cô lập; Core ghi lại bằng chứng của bản riêng đó và tách đề xuất của tác vụ. Đây chưa phải bản gộp: review và giao hàng làm trên ứng viên đã gộp."
                 : "Sau khi worker trả kết quả, Core đặt các thay đổi vào một worktree Git tạm để kiểm và tách riêng đề xuất của tác vụ. Đây chưa phải bản gộp: review và giao hàng làm trên ứng viên đã gộp.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    Text(header(item)).font(.callout).foregroundStyle(Palette.secondaryText)
                    if let digest = item.isolationDigest {
                        Text("Bằng chứng cô lập: \(digest.prefix(12))…")
                            .font(.caption).monospaced().foregroundStyle(Palette.secondaryText)
                            .help(digest)
                            .accessibilityLabel("Mã băm không gian cô lập \(digest)")
                    }
                    if item.files.isEmpty {
                        Text("Không có tệp nào.").font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                    ForEach(item.files) { file in
                        TaskProposalFileRow(file: file) { open = OpenFile(seq: item.seq, file: file, taskID: item.taskId) }
                    }
                    if let receipt = receipts.first(where: { $0.seq == item.seq })?.receipt {
                        Text(WorkerText.receipt(receipt)).font(.caption).foregroundStyle(Palette.secondaryText)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(Metrics.sm)
        .background(Palette.secondaryText.opacity(0.06), in: .rect(cornerRadius: Metrics.rowRadius))
        .sheet(item: $open) { target in
            TaskDiffSheet(target: target, loadDiff: loadDiff)
        }
        // A diff belongs to the run it was opened from.
        .onChange(of: runID) { open = nil }
    }

    private func header(_ item: CoreIPC.TaskWorkspace) -> String {
        var parts = ["Lần hoàn tất #\(item.seq)", item.executor]
        if item.reused { parts.append("dùng lại checkpoint") }
        let changed = item.files.filter { $0.kind != .unchanged }.count
        parts.append("\(changed)/\(item.files.count) tệp đổi")
        return parts.joined(separator: " · ")
    }
}

struct TaskProposalFileRow: View {
    let file: CoreIPC.WorkspaceFile
    let open: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: symbol).foregroundStyle(tone.mark).accessibilityHidden(true)
            Text(file.path).monospaced().lineLimit(1).truncationMode(.middle)
            Spacer(minLength: Metrics.md)
            if file.kind == .unchanged {
                Text("không đổi").foregroundStyle(Palette.secondaryText)
            } else {
                if file.additions > 0 { Text("+\(file.additions)").foregroundStyle(Tone.evidence.text).monospacedDigit() }
                if file.deletions > 0 { Text("−\(file.deletions)").foregroundStyle(Tone.error.text).monospacedDigit() }
                Button("Xem diff", action: open).buttonStyle(.link)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kind) \(file.path), thêm \(file.additions) dòng, bớt \(file.deletions) dòng")
    }

    private var kind: String {
        switch file.kind {
        case .created: "Tạo mới"
        case .modified: "Sửa"
        case .unchanged: "Không đổi"
        }
    }

    private var symbol: String {
        switch file.kind {
        case .created: "plus.square"
        case .modified: "pencil"
        case .unchanged: "equal.square"
        }
    }

    private var tone: Tone { file.kind == .unchanged ? .neutral : .active }
}

/// One file's diff, requested when the sheet opens and dropped when it closes.
struct TaskDiffSheet: View {
    let target: TaskProposalSection.OpenFile
    let loadDiff: (Int64, String) async -> AppModel.TaskDiffOutcome
    @Environment(\.dismiss) private var dismiss
    @State private var outcome: AppModel.TaskDiffOutcome?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text("Đề xuất của tác vụ \(target.taskID)").font(.title3).bold()
                Text("\(target.file.path) · lần hoàn tất #\(target.seq) · +\(target.file.additions) −\(target.file.deletions)")
                    .monospaced().font(.callout).foregroundStyle(Palette.secondaryText)
                Text("Diff so với dự án lúc tác vụ bắt đầu. Chưa phải bản gộp cuối cùng.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            switch outcome {
            case nil:
                ProgressView("Đang lấy diff từ Core…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .diff(let text):
                ScrollView(.vertical) { DiffText(diff: text) }
            case .unavailable(let reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Tone.attention.text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            HStack {
                Spacer()
                Button("Đóng") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(Metrics.inspectorPadding)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 420, idealHeight: 560)
        .task { outcome = await loadDiff(target.seq, target.file.path) }
    }
}
