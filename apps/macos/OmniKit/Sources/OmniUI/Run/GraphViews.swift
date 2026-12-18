import OmniCore
import SwiftUI

enum TaskLayout: String, CaseIterable, Identifiable {
    case list, graph
    var id: String { rawValue }
    var title: String { self == .list ? "Danh sách" : "Đồ thị" }
}

/// One graph node as a list row: status, owner and executor, wave, attempt, reuse and shared files.
struct GraphNodeRow: View {
    let node: GraphNodeView
    let shared: [SharedPath]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Text(node.id).monospaced().foregroundStyle(Palette.secondaryText))  \(Text(node.task).fontWeight(.medium))")
                    .lineLimit(2)
                Spacer(minLength: Metrics.md)
                GraphStatusLabel(status: node.status)
            }
            Text(people).font(.callout).foregroundStyle(Palette.secondaryText)
            HStack(spacing: Metrics.sm) {
                if node.reused {
                    Label("Dùng lại checkpoint", systemImage: "arrow.uturn.backward.circle").foregroundStyle(Tone.evidence.text)
                }
                ForEach(sharedHere) { path in
                    Label("Dùng chung \(path.path)", systemImage: "arrow.triangle.merge")
                        .foregroundStyle(path.status == "conflict" ? Tone.attention.text : Palette.secondaryText)
                        .help("\(path.first) và \(path.second) · \(SharedPathStatus.title(path))")
                }
            }
            .font(.callout)
            if !node.blockedBy.isEmpty, node.status != "completed" {
                Label("Chờ \(node.blockedBy.joined(separator: ", "))", systemImage: "arrow.turn.down.right")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if let reason = node.reason, node.status == "failed" || node.status == "blocked" {
                Label(FailureReason.title(reason), systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Tone.error.text)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var people: String {
        let executor = node.executor == node.owner ? node.owner : "\(node.executor) chạy thay \(node.owner)"
        let attempt = node.attempt.map { " · lần bắt đầu \($0)" } ?? ""
        let depth = node.criticalDepth.map { " · chuỗi dài nhất \($0) tác vụ" } ?? ""
        return "Phụ trách: \(executor) · đợt \(node.wave)\(attempt)\(depth)"
    }

    private var sharedHere: [SharedPath] {
        shared.filter { $0.first == node.id || $0.second == node.id }
    }
}

struct GraphStatusLabel: View {
    let status: String

    var body: some View {
        let (title, symbol, tone): (String, String, Tone) = switch status {
        case "queued": ("Đang chờ", "clock", .neutral)
        case "running": ("Đang chạy", "circle.dotted", .active)
        case "completed": ("Xong", "checkmark.circle.fill", .evidence)
        case "failed": ("Lỗi", "exclamationmark.octagon", .error)
        case "blocked": ("Bị chặn", "nosign", .neutral)
        default: (status, "circle", .neutral)
        }
        Label {
            Text(title).foregroundStyle(tone.text)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tone.mark)
        }
        .font(.callout)
    }
}

enum SharedPathStatus {
    static func title(_ path: SharedPath) -> String {
        switch path.status {
        case "overlap": "hai tác vụ cùng ghi"
        case "conflict": "đang giải xung đột"
        case "resolved": path.method == "editor" ? "đã gộp bằng agent" : "đã gộp ba chiều"
        default: path.status
        }
    }
}

enum FailureReason {
    static func title(_ reason: String) -> String {
        switch reason {
        case "quota": "Hết hạn mức CLI"
        case "timeout": "Quá thời gian"
        case "invalid_output": "Kết quả không hợp lệ"
        case "worker_error": "Worker lỗi"
        case "auth_required": "CLI cần đăng nhập"
        case RunStore.restartReason: "Core khởi động lại"
        default: ExecutionText.reason(reason) ?? reason
        }
    }
}

/// Recovery in event order: failures, replans, revisions, selections and checkpoint reuse.
struct RecoveryStepRow: View {
    let step: RecoveryStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: symbol).foregroundStyle(tone.mark)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail { Text(detail).font(.callout).foregroundStyle(Palette.secondaryText) }
            }
            Spacer(minLength: Metrics.md)
            Text(step.at, format: .dateTime.hour().minute().second()).font(.callout).foregroundStyle(Palette.secondaryText)
        }
        .accessibilityElement(children: .combine)
    }

    private var tasks: String { step.taskIDs.joined(separator: ", ") }

    private var title: String {
        switch step.kind {
        case .failed: "\(tasks) lỗi"
        case .replan: "Lead lập lại kế hoạch cho \(tasks.isEmpty ? "tác vụ lỗi" : tasks)"
        case .revised: "Bản sửa đồ thị r\(step.revision ?? 0)"
        case .selected: "Bạn chọn \(step.worker ?? "worker") cho \(tasks)"
        case .restored: "Khôi phục kế hoạch của lần trước"
        case .reused: "\(tasks) dùng lại checkpoint hợp lệ"
        case .workspace: "Mở workspace lần \(step.attempt ?? 0)"
        case .correction: "Làm lại \(tasks) và các tác vụ phụ thuộc"
        case .stopped: "Bạn dừng lượt của \(tasks)"
        case .cancelled: "Bạn hủy \(tasks)"
        case .held: "Bạn giữ kết quả của \(tasks)"
        case .released: "Bạn thả kết quả của \(tasks)"
        }
    }

    private var detail: String? {
        switch step.kind {
        case .failed: step.reason.map(FailureReason.title)
        case .replan, .revised:
            [step.reason, step.retriesRemaining.map { "còn \($0) lần sửa đồ thị" }].compactMap(\.self).joined(separator: " · ")
        case .reused: "Không gọi CLI mới. Không phải bằng chứng test hay review."
        // Core lists checkpoints eligible for reuse here. Only task_reused proves a task skipped its CLI call.
        case .workspace where !step.taskIDs.isEmpty: "Checkpoint còn khớp: \(tasks). Chỉ tác vụ có dòng “dùng lại checkpoint” mới bỏ qua lượt CLI."
        case .cancelled: "Tác vụ bắt buộc bị hủy: ứng viên đầy đủ không thể hoàn tất."
        default: nil
        }
    }

    private var symbol: String {
        switch step.kind {
        case .failed: "exclamationmark.triangle"
        case .replan, .revised, .restored: "arrow.triangle.branch"
        case .selected, .stopped, .cancelled, .held, .released: "person.fill"
        case .reused: "arrow.uturn.backward.circle"
        case .workspace, .correction: "arrow.clockwise"
        }
    }

    private var tone: Tone {
        switch step.kind {
        case .failed: .error
        case .reused: .evidence
        default: .neutral
        }
    }
}
