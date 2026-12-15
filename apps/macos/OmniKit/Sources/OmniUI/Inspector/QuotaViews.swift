import OmniCore
import SwiftUI

/// P11: the run's quota policy and what Core observed. Only Core dispatches the one retry.
struct QuotaSection: View {
    let model: AppModel
    /// Limit the waits to one task; nil shows the whole run and its policy.
    var taskID: String? = nil
    @State private var enabled = false
    @State private var limit = 5 * 3600

    static let limits = [1800, 3600, 2 * 3600, 5 * 3600, 12 * 3600, 24 * 3600]

    var body: some View {
        if let quota = model.desktop?.quota {
            let waits = quota.waits.filter { taskID == nil || $0.taskId == taskID }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                if taskID == nil {
                    Text("Hạn mức CLI").bold()
                    policy(quota)
                } else if !waits.isEmpty {
                    Text("Chờ hạn mức").bold()
                }
                ForEach(waits) { WaitRow(wait: $0, paused: quota.status == "paused", policyOn: quota.active) }
                if taskID == nil {
                    ForEach(quota.observations.filter { o in !waits.contains { $0.provider == o.provider } },
                            id: \.provider) { ObservationRow(observation: $0, waiting: quota.active) }
                }
            }
            .onChange(of: quota.maxWaitSeconds, initial: true) { _, value in
                enabled = value > 0
                if value > 0 { limit = Self.limits.min { abs($0 - value) < abs($1 - value) } ?? value }
            }
        }
    }

    @ViewBuilder
    private func policy(_ quota: CoreIPC.QuotaView) -> some View {
        let live = quota.status == "running" || quota.status == "paused"
        let pending = model.desktop?.pendingQuota
        Text(Self.current(quota)).font(.callout).foregroundStyle(Palette.secondaryText)
        if live, model.desktop?.canSetQuotaPolicy == true {
            Toggle("Tự chạy lại khi CLI báo giờ hồi hạn mức", isOn: $enabled)
            if enabled {
                Picker("Chờ tối đa", selection: $limit) {
                    ForEach(Self.limits, id: \.self) { Text(QuotaText.limit($0).replacingOccurrences(of: "tối đa ", with: "")).tag($0) }
                }
            }
            let value = enabled ? limit : 0
            Button(value == 0 && quota.maxWaitSeconds > 0 ? "Tắt tự chạy lại" : "Lưu chính sách chờ") {
                Task { await model.setQuotaPolicy(maxWaitSeconds: value) }
            }
            .disabled(!model.canSendCommands || (value == quota.maxWaitSeconds && pending == nil))
            if let pending, let problem = pending.problem {
                Label(problem, systemImage: "questionmark.circle").foregroundStyle(Tone.attention.text).font(.callout)
                HStack {
                    Button("Lưu lại \(QuotaText.limit(pending.maxWaitSeconds))") {
                        Task { await model.setQuotaPolicy(maxWaitSeconds: pending.maxWaitSeconds) }
                    }
                    .disabled(!model.canSendCommands)
                    Button("Bỏ") { Task { await model.discardPendingQuota() } }
                }
            }
            Text("Core chỉ chờ khi CLI trả lỗi hạn mức có giờ hồi rõ ràng, và chỉ thử lại một lần cho mỗi CLI trong run này. Worker dự phòng và route được phép luôn được dùng trước. Chat, công cụ, giao hàng và API trả phí không bao giờ tự chạy lại. Tạm dừng, huỷ và khôi phục thủ công vẫn dùng như cũ.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    static func current(_ quota: CoreIPC.QuotaView) -> String {
        switch (quota.maxWaitSeconds, quota.active) {
        case (0, _): "Tự chạy lại khi hết hạn mức: tắt. Run mới, run chạy lại và run khôi phục đều bắt đầu ở trạng thái tắt."
        case (let s, true): "Core đang áp dụng: chờ \(QuotaText.limit(s))."
        case (let s, false): "Đã đặt chờ \(QuotaText.limit(s)), nhưng run không còn chạy nên Core không chờ và không hẹn giờ."
        }
    }
}

/// One wait: who, which CLI, the absolute reset with a local countdown, and the retry left.
struct WaitRow: View {
    let wait: CoreIPC.QuotaWait
    let paused: Bool
    var policyOn = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ProviderName.cli(wait.provider)) · \(QuotaText.subject(role: wait.role, task: wait.taskId))")
            Text(QuotaText.state(wait.state)).foregroundStyle(wait.isOpen ? Tone.attention.text : Palette.secondaryText)
            if let reset = wait.resetAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let time = Date(timeIntervalSince1970: TimeInterval(reset)).formatted(date: .abbreviated, time: .standard)
                    let left = wait.isOpen ? QuotaText.countdown(to: reset, now: context.date) : nil
                    Text("Hồi lúc \(time)" + (left.map { " · \($0)" } ?? (wait.state == "waiting" ? " · đã tới giờ, Core quyết định lúc thử lại" : "")))
                }
            } else {
                Text("Không rõ lúc hồi")
            }
            if wait.state == "waiting", paused {
                Text("Run đang tạm dừng: Core giữ lượt thử lại tới khi bạn tiếp tục, và không kéo dài giới hạn chờ.")
            }
            if wait.isOpen, !policyOn {
                Text("Chính sách chờ đã tắt: Core đóng lượt chờ này và đi theo khôi phục thường, không tự thử lại.")
            } else if wait.isOpen {
                Text("Còn \(wait.remainingRetries ?? 0) lần tự thử lại")
            }
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
        .accessibilityElement(children: .combine)
    }
}

/// The latest quota report from one CLI. Without a structured reset Core never starts a timer.
struct ObservationRow: View {
    let observation: CoreIPC.QuotaObservation
    let waiting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(ProviderName.cli(observation.provider)) báo hết hạn mức · \(QuotaText.subject(role: observation.role, task: observation.taskId))")
            if let reset = observation.resetAt {
                Text("Hồi lúc \(Date(timeIntervalSince1970: TimeInterval(reset)).formatted(date: .abbreviated, time: .standard))")
            } else {
                Text("CLI không báo giờ hồi rõ ràng nên Core không chờ; tác vụ đi theo khôi phục thường.")
            }
            if waiting, observation.resetAt != nil {
                Text("Không có lượt chờ: Core đã dùng worker dự phòng hoặc route khác được phép trước, hoặc lượt thử lại đã dùng.")
            }
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
        .accessibilityElement(children: .combine)
    }
}

enum ProviderName {
    static func cli(_ provider: String) -> String {
        Runtime(rawValue: provider)?.displayName ?? provider
    }
}

/// The run inspector when no task is selected: the quota policy and waits.
struct RunQuotaInspector: View {
    let model: AppModel

    var body: some View {
        InspectorPane(title: "Run này", subtitle: model.run.map { "#\($0.id)" }) {
            QuotaSection(model: model)
            LocalToolsSection(model: model)
            ContextBudgetSection(budget: model.desktop?.contextBudget, selected: model.desktop?.leadNotes ?? [],
                                 newRun: { model.newRunRequested = true })
            if model.desktop?.canReadExecutionReport == true, model.desktop?.facts.mode != .rehearse {
                ExecutionUsageSection(model: model)
            }
            Text("Chọn một tác vụ để xem chi tiết, phạm vi và lệnh.").font(.callout).foregroundStyle(Palette.secondaryText)
        } actions: {
            EmptyView()
        }
    }
}
