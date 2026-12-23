import OmniCore
import SwiftUI

/// A raw Core run status as a symbol plus a word. Orange only where the person is needed.
public struct RunStatus: Equatable, Sendable {
    public let title: String
    public let symbol: String
    public let tone: Tone

    /// - Parameter waiting: a run Core still counts as running stands at a decision.
    init(_ status: String, waiting: Bool) {
        self.init(waiting && status == "running" ? "awaiting_human" : status)
    }

    public init(_ status: String, rehearsal: Bool = false) {
        (title, symbol, tone) = switch status {
        case "running": ("Đang chạy", "circle.dotted", .active)
        case "paused": ("Tạm dừng", "pause.circle", .neutral)
        case "cancelling": ("Đang hủy", "xmark.circle", .neutral)
        case "interrupted": ("Bị ngắt", "bolt.horizontal.circle", .attention)
        case "failed": ("Lỗi", "exclamationmark.octagon", .error)
        case "cancelled": ("Đã hủy", "xmark.circle", .neutral)
        case "awaiting_human": ("Chờ bạn", "person.fill", .attention)
        case "rejected": ("Đã từ chối", "hand.thumbsdown", .neutral)
        case "integrated": ("Đã tích hợp", "checkmark.seal.fill", .evidence)
        case "disconnected": ("Mất kết nối", "bolt.horizontal.circle", .error)
        default: (status, "circle", .neutral)
        }
    }
}

struct RunStatusLabel: View {
    let status: RunStatus

    init(_ raw: String) { status = RunStatus(raw) }

    var body: some View {
        Label {
            Text(status.title).foregroundStyle(status.tone.text)
        } icon: {
            Image(systemName: status.symbol).foregroundStyle(status.tone.mark)
        }
        .font(.callout)
    }
}

/// Run-level controls, separate from per-turn controls in the task inspector.
struct RunControls: View {
    let model: AppModel
    let facts: RunFacts
    let confirmCancel: () -> Void

    var body: some View {
        if facts.status == "paused" {
            Button("Tiếp tục run", systemImage: "play.fill") { Task { await model.controlRun(.resume) } }
                .help("Tiếp tục run. Kết quả đang giữ được công bố.")
                .disabled(!model.canSendCommands)
        } else {
            Button("Tạm dừng run", systemImage: "pause.fill") { Task { await model.controlRun(.pause) } }
                .help(facts.status == "running" ? "Giữ sự kiện tiếp theo. Lệnh gọi model đang chạy vẫn có thể hoàn tất." : "Chỉ tạm dừng được run đang chạy.")
                .disabled(facts.status != "running" || !model.canSendCommands)
        }
        Button("Hủy run", systemImage: "stop.fill", action: confirmCancel)
            .help(facts.isActive ? "Hủy toàn bộ run sau khi xác nhận." : "Run đã kết thúc.")
            .disabled(!facts.isActive || facts.status == "cancelling" || !model.canSendCommands)
    }
}
