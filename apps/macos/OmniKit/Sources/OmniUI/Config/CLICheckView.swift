import OmniCore
import SwiftUI

/// Words and links for the CLI check page. Every state comes from Core's sign-in
/// status command; nothing is inferred from a version alone.
enum CLICheckText {
    static func state(_ row: CoreIPC.CLIStatus) -> String {
        switch row.state {
        case .ready: "Đã sẵn sàng"
        case .signedOut: "Chưa đăng nhập"
        case .notInstalled: "Chưa cài"
        case .unknown: reason(row.reason).map { "Không rõ: \($0)" } ?? "Không rõ (\(row.reason))"
        }
    }

    static func reason(_ code: String) -> String? {
        switch code {
        case "timeout": "lệnh kiểm tra không trả lời trong 10 giây"
        case "keyring_locked": "chuỗi khóa (Keychain) đang khóa"
        case "unrecognized_output": "CLI trả lời theo cách Omni chưa đọc được"
        case "start_failed": "không chạy được CLI"
        case "interrupted": "lần kiểm tra bị ngắt"
        default: nil
        }
    }

    static func tone(_ state: CoreIPC.CLIState) -> Tone {
        switch state {
        case .ready: .evidence
        case .signedOut, .unknown: .attention
        case .notInstalled: .error
        }
    }

    static func icon(_ state: CoreIPC.CLIState) -> String {
        switch state {
        case .ready: "checkmark.circle.fill"
        case .signedOut: "person.crop.circle.badge.exclamationmark"
        case .notInstalled: "xmark.circle"
        case .unknown: "questionmark.circle"
        }
    }

    static func catalogError(_ code: String) -> String? {
        switch code {
        case "": nil
        case "timeout": "Quét model quá 20 giây."
        case "output_limit": "CLI trả về quá nhiều dữ liệu khi quét model."
        case "empty_catalog": "CLI không trả về model nào."
        case "not_installed": "CLI chưa được cài."
        default: "Không quét được danh sách model."
        }
    }

    static func source(_ code: String) -> String {
        switch code {
        case "app-server": "codex app-server"
        case "list_models": "claude list_models"
        case "cli": "agy models"
        default: code
        }
    }

    static func installPage(_ runtime: Runtime) -> URL {
        switch runtime {
        case .codex: URL(string: "https://developers.openai.com/codex/cli")!
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")!
        case .agy: URL(string: "https://antigravity.google/docs")!
        }
    }

    static func signInGuide(_ runtime: Runtime) -> URL {
        switch runtime {
        case .codex: URL(string: "https://developers.openai.com/codex/auth")!
        case .claude: URL(string: "https://code.claude.com/docs/en/authentication")!
        case .agy: URL(string: "https://antigravity.google/docs/install?tab=cli")!
        }
    }

    /// The page opens by itself until the first check is saved.
    static func opensFirst(_ report: CoreIPC.CLIStatusReport?) -> Bool {
        report.map { !$0.hasChecked } ?? false
    }

    /// Warn when a CLI of the open preset is not ready, or when no CLI is ready.
    static func needsAttention(_ report: CoreIPC.CLIStatusReport?, preset: Set<Runtime>) -> Bool {
        guard let report, report.hasChecked else { return false }
        let ready = Set(report.rows.filter { $0.state == .ready }.map(\.provider))
        return ready.isEmpty || !preset.isSubset(of: ready)
    }

    static func time(_ seconds: Int64?) -> String {
        guard let seconds else { return "chưa quét" }
        return Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .omitted, time: .shortened)
    }
}

/// "Kiểm tra CLI": whether each CLI is installed and signed in, and which models it offers.
struct CLICheckView: View {
    let workspace: WorkspaceModel
    @Environment(\.openURL) private var openURL
    @State private var launchFailed: Runtime?

    var body: some View {
        Form {
            if let report = workspace.cliStatus, report.hasChecked {
                ForEach(report.rows, id: \.provider) { row in
                    section(row)
                }
            } else {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Đang kiểm tra Codex CLI, Claude Code và Antigravity CLI…")
                            .foregroundStyle(Palette.secondaryText)
                    }
                }
            }
            if let error = workspace.readError {
                Section { Text(error).foregroundStyle(Tone.error.text) }
            }
            Section {
            } footer: {
                Text("Omni không đọc, lưu hay hiện thông tin đăng nhập. Mỗi CLI tự giữ phiên của nó. Kiểm tra và quét model không chạy model nào, nên không tốn hạn mức.")
                    .foregroundStyle(Palette.secondaryText)
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Kiểm tra lại", systemImage: "arrow.clockwise") {
                    Task { await workspace.checkCLIs(refresh: true) }
                }
                .disabled(workspace.checkingCLIs)
            }
        }
        .task {
            if workspace.cliStatus == nil { await workspace.checkCLIs(refresh: false) }
            if workspace.cliStatus?.hasChecked == false { await workspace.checkCLIs(refresh: true) }
        }
    }

    @ViewBuilder
    private func section(_ row: CoreIPC.CLIStatus) -> some View {
        Section {
            LabeledContent {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(CLICheckText.state(row))
                        .foregroundStyle(row.state == .ready ? Palette.secondaryText : CLICheckText.tone(row.state).text)
                        .multilineTextAlignment(.trailing)
                    if !row.version.isEmpty {
                        Text(row.version).monospaced().font(.callout).foregroundStyle(Palette.secondaryText)
                    }
                }
            } label: {
                Label {
                    Text(row.provider.displayName)
                } icon: {
                    Image(systemName: CLICheckText.icon(row.state)).foregroundStyle(CLICheckText.tone(row.state).mark)
                }
            }
            if let path = row.executable {
                Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
            }
            if let run = workspace.reportsRun, String(run) == workspace.model.run?.id,
               let report = workspace.reports?[row.provider], let count = report.observations {
                Text("Run #\(run) · \(count) lượt gọi · \(report.quota == "exhausted" ? "đã hết hạn mức" : "chưa rõ hạn mức còn lại")")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if let issue = row.editorIssue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.attention.text)
            } else if row.state != .notInstalled, !row.workerPinEligible {
                Text("Phiên bản chưa được chứng nhận cho worker.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            actions(row)
            if row.state == .ready { ModelListDisclosure(workspace: workspace, runtime: row.provider) }
        }
    }

    @ViewBuilder
    private func actions(_ row: CoreIPC.CLIStatus) -> some View {
        switch row.state {
        case .notInstalled:
            HStack {
                Text("Cài CLI theo trang chính thức, rồi bấm Kiểm tra lại.").foregroundStyle(Palette.secondaryText)
                Spacer()
                Button("Trang cài đặt") { openURL(CLICheckText.installPage(row.provider)) }
            }
        case .signedOut:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(row.signInCommand.joined(separator: " ")).monospaced().foregroundStyle(Palette.secondaryText)
                    Spacer()
                    Button("Hướng dẫn") { openURL(CLICheckText.signInGuide(row.provider)) }
                    Button("Đăng nhập trong Terminal") {
                        launchFailed = SignInLauncher.open(row.signInCommand) ? nil : row.provider
                    }
                    .buttonStyle(.borderedProminent)
                }
                if launchFailed == row.provider {
                    Text("Không mở được Terminal. Chạy lệnh trên trong Terminal rồi bấm Kiểm tra lại.")
                        .font(.callout).foregroundStyle(Tone.error.text)
                }
            }
        case .unknown:
            HStack {
                Spacer()
                Button("Kiểm tra lại") { Task { await workspace.checkCLIs(refresh: true) } }
                    .disabled(workspace.checkingCLIs)
            }
        case .ready:
            EmptyView()
        }
    }
}

/// The models one ready CLI offers, scanned without a model turn.
private struct ModelListDisclosure: View {
    let workspace: WorkspaceModel
    let runtime: Runtime
    @State private var expanded = false

    var body: some View {
        let catalog = workspace.catalogs[runtime]
        // A plain button row, not a DisclosureGroup: it answers accessibility presses reliably.
        Button {
            expanded.toggle()
        } label: {
            HStack {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(Palette.secondaryText)
                Text("Model")
                Spacer()
                if workspace.catalogLoading.contains(runtime) {
                    ProgressView().controlSize(.small)
                } else if let catalog {
                    Text("\(catalog.models.count) model").foregroundStyle(Palette.secondaryText)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model của \(runtime.displayName)")
        .accessibilityValue(expanded ? "đang mở" : "đang đóng")
        .task { await workspace.catalog(for: runtime) }
        if expanded {
            if let catalog {
                if let error = CLICheckText.catalogError(catalog.error) {
                    Text(error).font(.callout).foregroundStyle(Tone.attention.text)
                }
                ForEach(catalog.models) { option in row(option) }
                HStack {
                    Text("Quét lúc \(CLICheckText.time(catalog.scannedAt)) · \(CLICheckText.source(catalog.source))")
                        .font(.callout).foregroundStyle(Palette.secondaryText)
                    Spacer()
                    Button("Quét lại") { Task { await workspace.catalog(for: runtime, refresh: true) } }
                        .disabled(workspace.catalogLoading.contains(runtime))
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func row(_ option: CoreIPC.ModelOption) -> some View {
        LabeledContent {
            Text(option.efforts.isEmpty ? "không chỉnh effort" : option.efforts.joined(separator: " · "))
                .font(.callout).foregroundStyle(Palette.secondaryText)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(option.isDefault ? "\(option.label) · mặc định" : option.label)
                Text(option.resolvedModel.isEmpty || option.resolvedModel == option.id
                     ? option.id : "\(option.id) → \(option.resolvedModel)")
                    .monospaced().font(.callout).foregroundStyle(Palette.secondaryText)
            }
        }
    }
}
