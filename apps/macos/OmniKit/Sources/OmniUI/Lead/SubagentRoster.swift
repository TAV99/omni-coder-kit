import Foundation
import OmniCore

/// The `Subagents` pane's model (B2 Stage 1): the run's agent cards grouped by what the person
/// should look at first, each with its observed route and a local timer. History only; controls
/// still resolve against the live snapshot in Tasks.
@MainActor
enum SubagentRoster {
    enum Group: CaseIterable, Sendable {
        case needsYou, active, completed, stopped

        func title(count: Int) -> String {
            let name = switch self {
            case .needsYou: "Cần bạn"
            case .active: "Đang chạy"
            case .completed: "Xong"
            case .stopped: "Lỗi / Dừng"
            }
            return "\(name) · \(count)"
        }
    }

    /// How long the latest attempt ran. Computed locally; no extra Core calls.
    enum Timing: Equatable, Sendable {
        /// Ticking from the time of the attempt's start event.
        case running(since: Date)
        case finished(Int64)
        /// A reused checkpoint ran no new CLI turn.
        case reused
        /// Omni cannot know: not started, or the start event is not in the loaded log.
        case none

        var label: String? {
            switch self {
            case .finished(let ms): Self.clock(ms / 1000)
            case .reused: "—"
            case .running, .none: nil
            }
        }

        static func clock(_ seconds: Int64) -> String {
            seconds >= 3600
                ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
                : String(format: "%d:%02d", seconds / 60, seconds % 60)
        }
    }

    struct Row: Identifiable, Equatable {
        let card: CoreIPC.AgentCard
        let group: Group
        let name: String
        /// Observed CLI and model of the latest attempt, else the configured one.
        let route: String?
        let subtitle: String
        let timing: Timing

        var id: String { card.cardId }
    }

    struct Section: Identifiable, Equatable {
        let group: Group
        let rows: [Row]
        var id: Group { group }
    }

    /// Non-empty groups in reading order. `waiting` holds task IDs with a question for the person;
    /// `started` resolves an event sequence to its time when that event is in the loaded log.
    static func sections(deck: AgentDeck, waiting: Set<String>, started: (Int64) -> Date?) -> [Section] {
        let rows = deck.cards.map { row($0, waiting: waiting, started: started) }
        return Group.allCases.compactMap { group in
            let members = rows.filter { $0.group == group }
            return members.isEmpty ? nil : Section(group: group, rows: members)
        }
    }

    static func row(_ card: CoreIPC.AgentCard, waiting: Set<String>, started: (Int64) -> Date?) -> Row {
        let needsYou = card.taskId.map(waiting.contains) ?? false
        let group: Group = if needsYou { .needsYou } else {
            switch card.status {
            case "completed", "approved", "replaced": .completed
            case "failed", "rejected", "needs_fix", "blocked", "cancelled", "interrupted": .stopped
            default: .active
            }
        }
        let label = card.isReviewer ? "Review" : card.taskId ?? card.cardId
        let status = needsYou ? "Cần bạn trả lời" : AgentCardRow.status(card.status)
        return Row(card: card, group: group, name: card.isReviewer ? "Reviewer" : card.executor,
                   route: route(card), subtitle: "\(label) · \(status)", timing: timing(card, started: started))
    }

    static func route(_ card: CoreIPC.AgentCard) -> String? {
        guard let attempt = card.attempts.last, !attempt.reused else { return nil }
        let provider = attempt.provider ?? attempt.configuredProvider
        guard let provider, !provider.isEmpty else { return nil }
        let name = Runtime(rawValue: provider)?.displayName ?? provider
        let model = [attempt.model, attempt.configuredModel].compactMap(\.self).first { !$0.isEmpty }
        return "\(name) · \(model ?? "model mặc định")"
    }

    static func timing(_ card: CoreIPC.AgentCard, started: (Int64) -> Date?) -> Timing {
        guard let attempt = card.attempts.last else { return .none }
        if attempt.reused { return .reused }
        if attempt.finishedSeq == nil, attempt.state == "running" {
            return started(attempt.startedSeq).map { .running(since: $0) } ?? .none
        }
        return attempt.elapsedMs.map { .finished($0) } ?? .none
    }

    /// The collapsed delegation line in the Lead thread.
    static func clusterTitle(_ deck: AgentDeck) -> String {
        var names: [String] = []
        for name in deck.cards.map({ $0.isReviewer ? "Reviewer" : $0.executor }) where !names.contains(name) { names.append(name) }
        let shown = Array(names.prefix(3))
        let rest = names.count - shown.count
        let list = rest > 0 ? shown.joined(separator: ", ") + " và \(rest) agent khác"
            : shown.count > 1 ? shown.dropLast().joined(separator: ", ") + " và " + shown.last! : shown.joined()
        return "\(list) đã cập nhật"
    }
}
