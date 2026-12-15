import Foundation
import OmniCore

/// The icon, word and tone for a task state, so state never depends on color alone.
public struct TaskStatus: Equatable, Sendable {
    public var title: String
    public var symbol: String
    public var tone: Tone

    /// While Core is not connected, running statuses are frozen at the snapshot time.
    public init(_ state: TaskState, frozenAt: Date?) {
        self.init(state)
        if let frozenAt, state.isRunning {
            title += " · lúc \(frozenAt.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)))"
            symbol = "pause.circle"
            tone = .neutral
        }
    }

    public init(_ state: TaskState) {
        switch state {
        case .waiting:
            (title, symbol, tone) = ("Đang chờ", "clock", .neutral)
        case .running(let step):
            let word = switch step {
            case "read": "Đang đọc"
            case "fix": "Đang sửa"
            case "review": "Đang review"
            default: "Đang viết"
            }
            (title, symbol, tone) = (word, "circle.dotted", .active)
        case .interrupted:
            (title, symbol, tone) = ("Gián đoạn", "exclamationmark.triangle", .attention)
        case .needsYou:
            (title, symbol, tone) = ("Cần bạn", "person", .attention)
        case .proposed:
            (title, symbol, tone) = ("Đã đề xuất", "doc.text", .neutral)
        case .reviewPassed:
            (title, symbol, tone) = ("Review đạt", "checkmark.circle", .evidence)
        case .reviewFailed:
            (title, symbol, tone) = ("Review chưa đạt", "xmark.circle", .attention)
        case .accepted:
            (title, symbol, tone) = ("Đã chấp nhận", "checkmark.seal", .evidence)
        case .rejected:
            (title, symbol, tone) = ("Đã từ chối", "minus.circle", .neutral)
        case .cancelled:
            (title, symbol, tone) = ("Đã hủy", "slash.circle", .neutral)
        }
    }
}
