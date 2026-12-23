import OmniCore
import SwiftUI

/// The Core service pins editor versions only when a person submits the run or team preview.
struct ExecutionPolicySection: View {
    @Binding var policy: CoreIPC.ExecutionPolicy?
    let mode: DesktopMode
    /// CLIs used by the team's workers, in Runtime order.
    let providers: [Runtime]
    /// What this connection accepts. Rebuilt from health on each connection.
    let support: WorkerSupport
    /// The team the policy will run with, when the editor knows it, for pin coverage.
    var team: [CoreIPC.Agent]? = nil
    /// Explicit version checks for pins. Nil where the editor cannot run one.
    var workspace: WorkspaceModel? = nil

    /// Presets inside Core's 1024–262144 byte range.
    static let byteLimits = [16_384, 32_768, 65_536, 131_072, 262_144]

    /// The preset sizes inside the advertised range, plus a size a repeated run brought in that is not
    /// one of them, so the picker never shows a blank selection for a limit Core accepted.
    static func byteChoices(keeping current: Int?, within range: ClosedRange<Int> = CoreIPC.ExecutionPolicy.workerBytesRange) -> [Int] {
        let offered = byteLimits.filter(range.contains)
        guard let current, !offered.contains(current) else { return offered }
        return (offered + [current]).sorted()
    }

    /// Workspaces this connection offers, plus the current value so a loaded policy is never rewritten.
    static func workspaceChoices(_ support: WorkerSupport, keeping current: CoreIPC.ExecutionPolicy.Workspace?) -> [CoreIPC.ExecutionPolicy.Workspace] {
        var choices: [CoreIPC.ExecutionPolicy.Workspace] = [.snapshot]
        if support.taskWorktrees { choices.append(.gitWorktree) }
        if support.isolated { choices.append(.isolated) }
        if let current, !choices.contains(current) { choices.append(current) }
        return choices
    }

    var body: some View {
        Section {
            if support.isolatedDefault {
                Label("Worker sửa tệp trong không gian cô lập", systemImage: "lock.shield")
                Text("Khi bạn gửi yêu cầu, Core kiểm tra và ghim phiên bản CLI, giới hạn tệp theo từng tác vụ và kiểm tra từng bản vá. Bạn duyệt kế hoạch trước khi worker chạy. Tệp dự án giữ nguyên cho đến khi bạn xác nhận giao thay đổi.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
                if mode == .coordinate {
                    Toggle("Tùy chỉnh lịch và ngân sách", isOn: Binding {
                        policy != nil
                    } set: { on in
                        policy = on ? CoreIPC.ExecutionPolicy(workerContext: .task, workspace: .isolated) : nil
                    })
                }
            } else {
                Label("Cập nhật Core để tạo run dùng worker cô lập.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Tone.error.text)
            }
            if mode == .coordinate, let current = policy {
                controls
                if let tools = current.workerTools {
                    pinRows(tools)
                    toolControls(tools)
                }
                budgetControls(current)
                ForEach(support.issues(current, team: team), id: \.self) { issue in
                    Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(Tone.error.text)
                }
            }
            if mode == .coordinate, policy != nil, let note = support.note {
                Text(note).font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if mode == .coordinate, policy != nil, policy?.runBudget == nil, let note = support.runBudgetNote {
                Text(note).font(.callout).foregroundStyle(Palette.secondaryText)
            }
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
        ForEach(providers, id: \.limitRowID) { provider in
            Picker("Tối đa cho \(provider.displayName)", selection: limit(provider)) {
                Text("Theo mức chung").tag(Int?.none)
                ForEach(Array(CoreIPC.ExecutionPolicy.parallelRange), id: \.self) { Text("\($0) tác vụ").tag(Optional($0)) }
            }
        }
        Text("Mỗi worker chạy tối đa một tác vụ một lúc. Giới hạn chỉ áp cho tác vụ chính của run này, không cho Lead, reviewer hay run khác.")
            .font(.callout).foregroundStyle(Palette.secondaryText)
        Picker("Giới hạn đầu vào worker", selection: Binding {
            policy?.maxWorkerBytes
        } set: { policy?.maxWorkerBytes = $0 }) {
            Text("Không giới hạn").tag(Int?.none)
            ForEach(Self.byteChoices(keeping: policy?.maxWorkerBytes, within: support.workerBytesRange), id: \.self) {
                Text(ExecutionText.exactBytes($0)).tag(Optional($0))
            }
        }
        Text(policy?.maxWorkerBytes != nil
             ? "Giới hạn ngữ cảnh: Core từ chối gửi một lời nhắc vượt mức này; run dừng với lỗi riêng, không phải lỗi hạn mức. Không có gì tự nâng giới hạn."
             : "Giới hạn ngữ cảnh: không đặt. Worker sửa tệp vẫn chịu mức nguồn mặc định \(ExecutionText.bytes(support.capabilities?.limits.defaultEditorBytes ?? 32_768)) mỗi worker.")
            .font(.callout).foregroundStyle(Palette.secondaryText)
    }

    @ViewBuilder
    private func toolControls(_ tools: CoreIPC.WorkerTools) -> some View {
        LabeledContent("Số lần gọi mỗi lượt") {
            HStack(spacing: Metrics.sm) {
                Text("\(tools.maxCalls)").monospacedDigit()
                Stepper("Số lần gọi mỗi lượt", value: toolField(\.maxCalls), in: support.callsRange ?? CoreIPC.WorkerTools.callsRange)
                    .labelsHidden()
            }
        }
        LabeledContent("Thời gian mỗi lần gọi") {
            HStack(spacing: Metrics.sm) {
                Text("\(tools.timeoutSeconds) giây").monospacedDigit()
                Stepper("Thời gian mỗi lần gọi", value: toolField(\.timeoutSeconds),
                        in: support.timeoutRange ?? CoreIPC.WorkerTools.timeoutRange, step: 5)
                    .labelsHidden()
            }
        }
    }

    /// Run budget: off by default, both limits explicit when on. Typed values are kept exactly, even
    /// outside the advertised range, so the refusal below explains them instead of a silent clamp.
    @ViewBuilder
    private func budgetControls(_ current: CoreIPC.ExecutionPolicy) -> some View {
        Toggle(RunBudgetText.title, isOn: Binding {
            policy?.runBudget != nil
        } set: { on in
            policy?.runBudget = on ? .suggested(calls: support.budgetCallsRange, retries: support.budgetRetriesRange) : nil
        })
        .disabled(!support.runBudget && current.runBudget == nil)
        .accessibilityHint("Giới hạn tổng lượt gọi mô hình và số lần tự thử lại cho cả run")
        if let budget = current.runBudget {
            budgetField(RunBudgetText.callsLabel, \.maxCalls, range: support.budgetCallsRange ?? CoreIPC.RunBudget.callsRange,
                        shown: "\(budget.maxCalls) lượt")
            Text(RunBudgetText.scope).font(.callout).foregroundStyle(Palette.secondaryText)
            budgetField(RunBudgetText.retriesLabel, \.maxAutoRetries, range: support.budgetRetriesRange ?? CoreIPC.RunBudget.retriesRange,
                        shown: RunBudgetText.retries(budget.maxAutoRetries))
            Text(RunBudgetText.retryScope).font(.callout).foregroundStyle(Palette.secondaryText)
        } else {
            Text("Tắt: run không có giới hạn chung về lượt gọi hay số lần tự thử lại, như trước.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    private func budgetField(_ title: String, _ path: WritableKeyPath<CoreIPC.RunBudget, Int>, range: ClosedRange<Int>,
                             shown: String) -> some View {
        let value = Binding { policy?.runBudget?[keyPath: path] ?? range.lowerBound } set: { policy?.runBudget?[keyPath: path] = $0 }
        return LabeledContent(title) {
            HStack(spacing: Metrics.sm) {
                TextField(title, value: value, format: .number.grouping(.never))
                    .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit()
                    .frame(width: 64)
                Stepper(title, value: value, in: range).labelsHidden()
            }
            .accessibilityElement(children: .contain)
            .accessibilityValue(shown)
        }
        .help("Từ \(range.lowerBound) đến \(range.upperBound)")
    }

    @ViewBuilder
    private func pinRows(_ tools: CoreIPC.WorkerTools) -> some View {
        let check = workspace?.currentWorkerPins
        HStack {
            Text("Phiên bản CLI được ghim").font(.callout).bold()
            Spacer()
            if let workspace {
                Button(check == nil ? "Kiểm tra phiên bản" : "Kiểm tra lại", systemImage: "arrow.clockwise") {
                    Task { await workspace.checkWorkerVersions() }
                }
                .disabled(workspace.checkingWorkerPins || !support.workerTools)
                .help("Chạy lệnh --version của từng CLI một lần. Không đăng nhập, không gọi model.")
            }
        }
        ForEach(tools.versions.keys.sorted(), id: \.self) { name in
            let saved = tools.versions[name]
            let row = check?.rows.first { $0.provider.rawValue == name }
            Text(name + " · " + Self.pinStatus(saved: saved, row: row, checked: check != nil,
                                              confirmed: saved.map { check?.confirms(name, $0) == true } ?? false))
                .font(.caption).foregroundStyle(Palette.secondaryText)
        }
        Button("Ghim lại khi gửi và dùng giới hạn mặc định") {
            policy?.workerTools = nil
            policy?.workerArtifacts = nil
        }
    }

    /// One line per CLI. A saved pin is always shown verbatim; the check only says whether it still matches.
    static func pinStatus(saved: String?, row: WorkerPinCheck.Row?, checked: Bool, confirmed: Bool) -> String {
        if let issue = row?.editorIssue {
            return (saved.map { "Đã ghim “\($0)” · " } ?? "") + issue
        }
        if let saved {
            let state = !checked ? "chưa kiểm lại trên kết nối này" : confirmed ? "khớp lần kiểm tra" : "không khớp lần kiểm tra; bỏ ghim rồi chọn lại"
            return "Đã ghim “\(saved)” · \(state)"
        }
        guard checked else { return "Chưa kiểm tra phiên bản" }
        guard let row else { return "Lần kiểm tra không có CLI này" }
        if row.pin != nil { return "Có thể ghim “\(row.display)”" }
        if !row.available { return "Không chạy được: \(row.detail)" }
        return "Phiên bản “\(row.display)” không ghim được (bị rút gọn, nhiều dòng hoặc quá dài)"
    }

    /// A field with Core's default shown when unset. Choosing the default still records the choice.
    private func field<Value>(_ path: WritableKeyPath<CoreIPC.ExecutionPolicy, Value?>, default value: Value) -> Binding<Value> {
        Binding { policy?[keyPath: path] ?? value } set: { policy?[keyPath: path] = $0 }
    }

    private func toolField(_ path: WritableKeyPath<CoreIPC.WorkerTools, Int>) -> Binding<Int> {
        Binding { policy?.workerTools?[keyPath: path] ?? 0 } set: { policy?.workerTools?[keyPath: path] = $0 }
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

/// The reviewed policy, one row per field, Core's defaults shown for absent fields. Pins are shown
/// verbatim so the person approves the exact versions Core will check.
struct ExecutionPolicySummary: View {
    let policy: CoreIPC.ExecutionPolicy

    static func rows(_ policy: CoreIPC.ExecutionPolicy) -> [(String, String)] {
        let limits = Runtime.allCases.compactMap { p in policy.limit(for: p).map { "\(p.displayName) \($0)" } }
        var rows = policy.autonomy.map { [(AutonomyText.title, AutonomyText.name($0))] } ?? []
        rows += [
            ("Thứ tự", ExecutionText.order(policy.effectiveOrder)),
            ("Song song tối đa", "\(policy.effectiveParallel) tác vụ"),
            ("Theo CLI", limits.isEmpty ? "theo mức chung" : limits.joined(separator: ", ")),
            ("Ngữ cảnh worker", ExecutionText.context(policy.effectiveContext)),
            ("Giới hạn đầu vào", policy.maxWorkerBytes.map(ExecutionText.exactBytes) ?? "không"),
            ("Nơi làm việc", ExecutionText.workspace(policy.effectiveWorkspace)),
        ]
        if let tools = policy.workerTools {
            let pins = tools.versions.keys.sorted().map { key in
                "\(Runtime(rawValue: key)?.displayName ?? key) “\(tools.versions[key] ?? "")”"
            }
            rows.append(("Phiên bản CLI", pins.isEmpty ? "chưa ghim" : pins.joined(separator: ", ")))
            rows.append(("Số lần gọi mỗi lượt", "\(tools.maxCalls)"))
            rows.append(("Thời gian mỗi lần gọi", "\(tools.timeoutSeconds) giây"))
        } else {
            rows.append(("Công cụ worker", "tắt"))
        }
        rows.append(("Artifact riêng", policy.usesArtifacts ? "bật · lưu trong Core" : "tắt"))
        rows += RunBudgetText.rows(policy.runBudget)
        if !policy.isRepresentable {
            rows.append(("Không hiểu", policy.unrepresentable.joined(separator: ", ")))
        }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            ForEach(Self.rows(policy), id: \.0) { row in
                LabeledContent(row.0, value: row.1)
            }
            if let autonomy = policy.autonomy {
                Text("\(AutonomyText.detail(autonomy, replans: true)) \(AutonomyText.always)").foregroundStyle(Palette.secondaryText)
            }
            if policy.runBudget != nil {
                Text(RunBudgetText.planNote).foregroundStyle(Palette.secondaryText)
            }
            if !policy.isRepresentable {
                Label("Bản app này không hiểu một phần lịch thực thi nên không duyệt, chạy lại hay gửi lại lịch này.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Tone.error.text)
            }
        }
        .font(.callout)
        .textSelection(.enabled)
    }
}

/// The provider-limit and pin rows share one Form section. With the plain `Runtime` as identity, SwiftUI
/// treated them as the same rows and drew pin checkboxes in place of the limit pickers.
extension Runtime {
    var limitRowID: String { "limit." + rawValue }
    var pinRowID: String { "pin." + rawValue }
}
