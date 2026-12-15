import OmniCore

/// A model the person can retry a task with.
public struct ModelChoice: Identifiable, Equatable, Sendable {
    public var model: String
    public var title: String
    public var detail: String
    public var isEnabled: Bool
    public var id: String { isEnabled ? model : "\(model)-api" }

    /// Subscription models each runtime offers. Paid API calls stay off until enabled in Nhà cung cấp.
    static let subscription: [Runtime: [String]] = [
        .codex: ["gpt"],
        .claude: ["claude-sonnet"],
        .agy: ["gemini-2.5-flash", "gemini-2.5-pro"],
    ]

    /// Same runtime first (same context), then other runtimes (plan and scope are handed over),
    /// then the failed model over the paid API, which is off.
    public static func options(for task: SquadTask) -> [ModelChoice] {
        let failedModel: Bool = if case .interrupted(let reason) = task.state { reason != RunStore.restartReason } else { true }
        let same = (subscription[task.runtime] ?? []).filter { failedModel == false || $0 != task.model }.map {
            ModelChoice(model: $0, title: ModelName.display($0), detail: "\(task.runtime.displayName) · gói thuê bao · cùng ngữ cảnh", isEnabled: true)
        }
        let others = Runtime.allCases.filter { $0 != task.runtime }.flatMap { runtime in
            (subscription[runtime] ?? []).prefix(1).map {
                ModelChoice(model: $0, title: ModelName.display($0), detail: "\(runtime.displayName) · gói thuê bao · chuyển giao kế hoạch và phạm vi", isEnabled: true)
            }
        }
        guard failedModel else { return same + others }
        let paid = ModelChoice(model: task.model, title: "\(ModelName.display(task.model)) qua API", detail: "Trả phí, đang tắt trong Nhà cung cấp", isEnabled: false)
        return same + others + [paid]
    }
}
