import OmniCore
import SwiftUI

/// D/E/F and W4–W7 controls for a new coordinated run. Off by default: an untouched draft sends no
/// policy, and Core keeps its legacy schedule. Isolation, worker tools and private artifacts are each
/// a separate opt-in, offered only when this connection advertises them. Nothing here changes a saved
/// policy on its own or raises a limit. Every value is reviewed again at the plan gate.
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
            Toggle("Tự đặt lịch thực thi cho worker", isOn: Binding {
                policy != nil
            } set: { on in
                policy = on ? CoreIPC.ExecutionPolicy() : nil
            })
            .disabled(mode != .coordinate && policy == nil)
            Text(mode == .coordinate
                 ? (policy == nil
                    ? "Tắt: Core chạy theo lịch mặc định như trước. Bật để chọn thứ tự, số tác vụ song song, ngữ cảnh worker, nơi worker làm việc và ngân sách toàn run. Bạn xem lại lịch này trước khi duyệt kế hoạch."
                    : "Core áp dụng lịch này sau khi bạn duyệt kế hoạch. Lead không đổi được các giới hạn.")
                 : "Chỉ có ở chế độ Điều phối, khi run tương tác và có test.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
            if mode == .coordinate, let current = policy {
                controls
                if current.isIsolated || current.workerTools != nil { toolControls(current) }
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
            ForEach(Self.byteChoices(keeping: policy?.maxWorkerBytes, within: support.workerBytesRange), id: \.self) {
                Text(ExecutionText.exactBytes($0)).tag(Optional($0))
            }
        }
        Text(policy?.maxWorkerBytes != nil
             ? "Giới hạn ngữ cảnh: Core từ chối gửi một lời nhắc vượt mức này; run dừng với lỗi riêng, không phải lỗi hạn mức. Không có gì tự nâng giới hạn."
             : "Giới hạn ngữ cảnh: không đặt. Worker sửa tệp vẫn chịu mức nguồn mặc định \(ExecutionText.bytes(support.capabilities?.limits.defaultEditorBytes ?? 32_768)) mỗi worker.")
            .font(.callout).foregroundStyle(Palette.secondaryText)
        if support.taskWorktrees || policy?.usesWorktrees == true {
            Picker("Nơi worker làm việc", selection: field(\.workspace, default: .snapshot)) {
                ForEach(Self.workspaceChoices(support, keeping: policy?.workspace), id: \.self) {
                    Text(ExecutionText.workspace($0)).tag($0)
                }
            }
            Text(Self.workspaceHelp(policy?.effectiveWorkspace ?? .snapshot))
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
    }

    static func workspaceHelp(_ workspace: CoreIPC.ExecutionPolicy.Workspace) -> String {
        switch workspace {
        case .snapshot:
            "Các tác vụ đọc cùng một ảnh chụp dự án, như trước."
        case .gitWorktree:
            "Worker vẫn nhận lời nhắc đã cố định như thường. Khi worker trả kết quả, Core đặt các thay đổi vào worktree Git tạm để kiểm, nên bạn xem được tệp và diff đề xuất của từng tác vụ. Tác vụ chỉ đọc không dùng Git. Review và giao hàng vẫn trên bản gộp."
        case .isolated:
            "Core dựng một bản riêng của các tệp được cấp cho từng tác vụ trước khi giao việc, với một gốc Git tổng hợp tách khỏi dự án. Cần ngữ cảnh “Chỉ tệp của tác vụ”. Không cấp thêm shell hay quyền tệp mới. Review và giao hàng vẫn trên bản gộp."
        case .unknown:
            "Bản app này không hiểu chế độ này nên không gửi lại hay duyệt thay đổi nó. Chọn chế độ khác để tạo lịch mới."
        }
    }

    @ViewBuilder
    private func toolControls(_ current: CoreIPC.ExecutionPolicy) -> some View {
        if support.workerTools || current.workerTools != nil {
            Toggle("Cho worker dùng công cụ đọc và sửa qua CLI đã ghim phiên bản", isOn: Binding {
                policy?.workerTools != nil
            } set: { on in
                if on {
                    let calls = support.callsRange.map { min(max(4, $0.lowerBound), $0.upperBound) } ?? 4
                    let timeout = support.timeoutRange.map { min(max(60, $0.lowerBound), $0.upperBound) } ?? 60
                    policy?.workerTools = CoreIPC.WorkerTools(versions: [:], maxCalls: calls, timeoutSeconds: timeout)
                } else {
                    policy?.workerTools = nil
                    policy?.workerArtifacts = nil
                }
            })
            .disabled(!support.workerTools && current.workerTools == nil)
            Text("Worker gửi từng thao tác đọc, tìm và vá; Core kiểm quyền tệp của tác vụ trước mỗi thao tác. Trước mỗi lần gọi, Core kiểm lại đúng phiên bản CLI đã ghim. Khớp phiên bản không có nghĩa là đã đăng nhập hay còn hạn mức.")
                .font(.callout).foregroundStyle(Palette.secondaryText)
        }
        if let tools = current.workerTools {
            pinRows(tools)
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
            if support.workerArtifacts || current.workerArtifacts != nil {
                Toggle("Lưu nội dung lớn thành artifact riêng trong Core", isOn: Binding {
                    policy?.workerArtifacts == true
                } set: { policy?.workerArtifacts = $0 ? true : nil })
                .disabled(!support.workerArtifacts && current.workerArtifacts != true)
                Text(current.usesArtifacts
                     ? "Lưu trữ: " + WorkerText.artifactStorage(support.capabilities?.limits)
                     : "Tắt: Core giữ checkpoint trong sự kiện như trước, với giới hạn nguồn mặc định.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
                Text(WorkerText.eventLimits(support.capabilities?.limits))
                    .font(.callout).foregroundStyle(Palette.secondaryText)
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
        ForEach(support.pinProviders, id: \.pinRowID) { cli in
            let saved = tools.versions[cli.rawValue]
            let row = check?.rows.first { $0.provider == cli }
            Toggle(isOn: Binding {
                saved != nil
            } set: { on in
                var versions = policy?.workerTools?.versions ?? [:]
                versions[cli.rawValue] = on ? row?.pin : nil
                policy?.workerTools?.versions = versions
            }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(cli.displayName)
                    Text(Self.pinStatus(saved: saved, row: row, checked: check != nil,
                                        confirmed: saved.map { check?.confirms(cli.rawValue, $0) == true } ?? false))
                        .font(.caption).foregroundStyle(Palette.secondaryText)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(saved == nil && row?.pin == nil)
            .accessibilityLabel("Ghim phiên bản \(cli.displayName)")
        }
        // A saved pin for a CLI the connection does not list stays visible, so it is never dropped silently.
        ForEach(tools.versions.keys.filter { key in !support.pinProviders.contains { $0.rawValue == key } }.sorted(), id: \.self) { key in
            Label("\(key): “\(tools.versions[key] ?? "")”", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(Tone.error.text)
        }
    }

    /// One line per CLI. A saved pin is always shown verbatim; the check only says whether it still matches.
    static func pinStatus(saved: String?, row: WorkerPinCheck.Row?, checked: Bool, confirmed: Bool) -> String {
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
        var rows = [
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
