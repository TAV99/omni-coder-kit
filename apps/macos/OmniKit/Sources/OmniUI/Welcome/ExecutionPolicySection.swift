import OmniCore
import SwiftUI

/// D/E/F controls for a new coordinated run. Off by default: an untouched draft sends no policy,
/// and Core keeps its legacy schedule. Every value here is reviewed again at the plan gate.
struct ExecutionPolicySection: View {
    @Binding var policy: CoreIPC.ExecutionPolicy?
    let mode: DesktopMode
    /// CLIs used by the team's workers, in Runtime order.
    let providers: [Runtime]
    /// Core offers private task worktrees.
    let worktrees: Bool

    /// Presets inside Core's 1024–262144 byte range.
    static let byteLimits = [16_384, 32_768, 65_536, 131_072, 262_144]

    /// The preset sizes, plus a size a repeated run brought in that is not one of them, so the
    /// picker never shows a blank selection for a limit Core accepted.
    static func byteChoices(keeping current: Int?) -> [Int] {
        guard let current, !byteLimits.contains(current) else { return byteLimits }
        return (byteLimits + [current]).sorted()
    }

    var body: some View {
        Section {
            Toggle("Tự đặt lịch thực thi cho worker", isOn: Binding {
                policy != nil
            } set: { on in
                policy = on ? CoreIPC.ExecutionPolicy() : nil
            })
            .disabled(mode != .coordinate && policy == nil)
            Text(mode == .coordinate
                 ? (policy == nil
                    ? "Tắt: Core chạy theo lịch mặc định như trước. Bật để chọn thứ tự, số tác vụ song song, ngữ cảnh worker và nơi worker làm việc. Bạn xem lại lịch này trước khi duyệt kế hoạch."
                    : "Core áp dụng lịch này sau khi bạn duyệt kế hoạch. Lead không đổi được các giới hạn.")
                 : "Chỉ có ở chế độ Điều phối, khi run tương tác và có test.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            if mode == .coordinate, policy != nil { controls }
        } header: {
            Text("Lịch thực thi")
        }
    }

    @ViewBuilder
    private var controls: some View {
        Picker("Thứ tự trong mỗi đợt", selection: field(\.order, default: .criticalPath)) {
            ForEach(CoreIPC.ExecutionPolicy.Order.allCases, id: \.self) { Text(ExecutionText.order($0)).tag($0) }
        }
        LabeledContent("Song song tối đa") {
            HStack(spacing: Metrics.sm) {
                Text("\(policy?.effectiveParallel ?? 4) tác vụ").monospacedDigit()
                Stepper("Song song tối đa", value: field(\.maxParallel, default: 4), in: CoreIPC.ExecutionPolicy.parallelRange)
                    .labelsHidden()
            }
        }
        ForEach(providers, id: \.self) { provider in
            Picker("Tối đa cho \(provider.displayName)", selection: limit(provider)) {
                Text("Theo mức chung").tag(Int?.none)
                ForEach(Array(CoreIPC.ExecutionPolicy.parallelRange), id: \.self) { Text("\($0) tác vụ").tag(Optional($0)) }
            }
        }
        Text("Mỗi worker chạy tối đa một tác vụ một lúc. Giới hạn chỉ áp cho tác vụ chính của run này, không cho Lead, reviewer hay run khác.")
            .font(.callout).foregroundStyle(Palette.secondaryText)
        Picker("Ngữ cảnh worker", selection: field(\.workerContext, default: .full)) {
            ForEach(CoreIPC.ExecutionPolicy.WorkerContext.allCases, id: \.self) { Text(ExecutionText.context($0)).tag($0) }
        }
        Text(policy?.effectiveContext == .task
             ? "Worker sửa tệp chỉ nhận nguồn của các tệp mình ghi. Chọn Toàn bộ nếu một tác vụ cần đọc mô-đun khác."
             : "Worker nhận toàn bộ nguồn đã cấp, như trước.")
            .font(.callout).foregroundStyle(Palette.secondaryText)
        Picker("Giới hạn đầu vào worker", selection: Binding {
            policy?.maxWorkerBytes
        } set: { policy?.maxWorkerBytes = $0 }) {
            Text("Không giới hạn").tag(Int?.none)
            ForEach(Self.byteChoices(keeping: policy?.maxWorkerBytes), id: \.self) { Text(ExecutionText.bytes($0)).tag(Optional($0)) }
        }
        if policy?.maxWorkerBytes != nil {
            Text("Core từ chối gửi một yêu cầu vượt giới hạn; run dừng với lỗi riêng, không phải lỗi hạn mức. Không có gì tự nâng giới hạn.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
        if worktrees {
            Picker("Nơi worker làm việc", selection: field(\.workspace, default: .snapshot)) {
                ForEach(CoreIPC.ExecutionPolicy.Workspace.allCases, id: \.self) { Text(ExecutionText.workspace($0)).tag($0) }
            }
            Text(policy?.usesWorktrees == true
                 ? "Worker vẫn nhận lời nhắc đã cố định như thường. Khi worker trả kết quả, Core đặt các thay đổi vào worktree Git tạm để kiểm, nên bạn xem được tệp và diff đề xuất của từng tác vụ. Tác vụ chỉ đọc không dùng Git. Review và giao hàng vẫn trên bản gộp."
                 : "Các tác vụ đọc cùng một ảnh chụp dự án, như trước.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    /// A field with Core's default shown when unset. Choosing the default still records the choice.
    private func field<Value>(_ path: WritableKeyPath<CoreIPC.ExecutionPolicy, Value?>, default value: Value) -> Binding<Value> {
        Binding { policy?[keyPath: path] ?? value } set: { policy?[keyPath: path] = $0 }
    }

    private func limit(_ provider: Runtime) -> Binding<Int?> {
        Binding {
            policy?.limit(for: provider)
        } set: { value in
            var limits = policy?.providerLimits ?? [:]
            limits[provider.rawValue] = value
            policy?.providerLimits = limits.isEmpty ? nil : limits
        }
    }
}

/// The reviewed policy, one row per field, Core's defaults shown for absent fields.
struct ExecutionPolicySummary: View {
    let policy: CoreIPC.ExecutionPolicy

    static func rows(_ policy: CoreIPC.ExecutionPolicy) -> [(String, String)] {
        let limits = Runtime.allCases.compactMap { p in policy.limit(for: p).map { "\(p.displayName) \($0)" } }
        return [
            ("Thứ tự", ExecutionText.order(policy.effectiveOrder)),
            ("Song song tối đa", "\(policy.effectiveParallel) tác vụ"),
            ("Theo CLI", limits.isEmpty ? "theo mức chung" : limits.joined(separator: ", ")),
            ("Ngữ cảnh worker", ExecutionText.context(policy.effectiveContext)),
            ("Giới hạn đầu vào", policy.maxWorkerBytes.map(ExecutionText.bytes) ?? "không"),
            ("Nơi làm việc", ExecutionText.workspace(policy.workspace ?? .snapshot)),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            ForEach(Self.rows(policy), id: \.0) { row in
                LabeledContent(row.0, value: row.1)
            }
        }
        .font(.callout)
    }
}
