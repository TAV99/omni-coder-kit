import OmniCore
import SwiftUI

/// What the main window shows when the app launches.
public enum LaunchStart: Equatable {
    /// Development launch variables name a project or run: open it in a Rust Core window.
    case launchVariables
    /// The sample preview, for builds that ship it.
    case sample
    /// No sample: the last project, or the page that asks for one. Used by the internal beta.
    case projectPicker

    /// Bundle ID of the internal beta build (`native/scripts/beta.py`).
    public static let betaBundleID = "dev.omni.native.beta"

    public static func resolve(bundleID: String?, environment: [String: String]) -> LaunchStart {
        if environment["OMNI_NATIVE_PROJECT"] != nil || environment["OMNI_NATIVE_RUN_ID"] != nil { return .launchVariables }
        return bundleID == betaBundleID ? .projectPicker : .sample
    }

    public static var current: LaunchStart {
        resolve(bundleID: Bundle.main.bundleIdentifier, environment: ProcessInfo.processInfo.environment)
    }
}

/// The beta's main window: the last project, or the first-launch page until one is chosen.
public struct ProjectHome: View {
    @State private var project: URL?
    @State private var start = StartModel()

    public init() {
        _project = State(initialValue: LastProject.load())
    }

    public var body: some View {
        if let project {
            RustWindow(project: project)
        } else {
            ProjectStartView(model: start) { project = $0 }
                .focusedSceneValue(\.adoptProject, AdoptProjectAction { project = $0 })
        }
    }
}

/// Gets Core and the CLI check ready while the person picks a folder.
@Observable
@MainActor
final class StartModel {
    enum Phase: Equatable { case starting, ready, failed(CoreProblem) }

    private(set) var phase = Phase.starting
    private(set) var report: CoreIPC.CLIStatusReport?
    private(set) var checking = false
    @ObservationIgnored private var client: RustCoreClient?
    @ObservationIgnored private let connect: @MainActor () async throws -> RustCoreClient

    init(connect: @escaping @MainActor () async throws -> RustCoreClient = { try await CoreLink.connect() }) {
        self.connect = connect
    }

    /// Back to the page, which prepares again when it appears.
    func retry() { phase = .starting }

    func prepare() async {
        phase = .starting
        do {
            client = try await connect()
            phase = .ready
        } catch {
            phase = .failed(CoreProblem(error))
            return
        }
        await check(refresh: false)
        if report?.hasChecked == false { await check(refresh: true) }
    }

    /// Asks each CLI again whether it is installed and signed in. Runs no model.
    func check(refresh: Bool) async {
        guard let client, client.supportsCLICheck, !checking else { return }
        checking = true
        defer { checking = false }
        if let fresh = try? await client.cliStatus(refresh: refresh) { report = fresh }
    }
}

/// The first launch: choose a folder, and see at a glance whether the CLIs are ready.
struct ProjectStartView: View {
    let model: StartModel
    let openProject: (URL) -> Void
    @Environment(\.openURL) private var openURL
    @State private var launchFailed = false

    var body: some View {
        if case .failed(let problem) = model.phase {
            CoreProblemView(problem: problem) { model.retry() }
                .frame(minWidth: 560, minHeight: 460)
        } else {
            page.task { await model.prepare() }
        }
    }

    private var page: some View {
        VStack(spacing: Metrics.inspectorPadding) {
            Text("Bạn muốn làm việc ở dự án nào?").font(.title).bold()
            GroupBox {
                VStack(spacing: Metrics.md) {
                    ForEach(Runtime.allCases, id: \.self) { runtime in row(runtime) }
                }
                .padding(Metrics.sm)
            }
            .frame(width: 420)
            Button("Chọn thư mục dự án…") { ProjectWindow.choose(openProject) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            VStack(spacing: Metrics.xs) {
                Text("Cần ít nhất một CLI sẵn sàng. Lần sau Omni mở thẳng dự án này.")
                if launchFailed {
                    Text("Không mở được Terminal. Mở Cài đặt để xem lệnh đăng nhập.").foregroundStyle(Tone.error.text)
                }
            }
            .font(.callout)
            .foregroundStyle(Palette.secondaryText)
        }
        .padding(Metrics.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .frame(minWidth: 560, minHeight: 460)
        // Back from a browser or Terminal, the answer may have changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard model.report?.rows.contains(where: { $0.state != .ready }) == true else { return }
            Task { await model.check(refresh: true) }
        }
    }

    private func row(_ runtime: Runtime) -> some View {
        let status = model.report.flatMap { $0.hasChecked ? $0.row(runtime) : nil }
        return HStack(spacing: Metrics.sm) {
            if let status {
                Image(systemName: CLICheckText.icon(status.state)).foregroundStyle(CLICheckText.tone(status.state).mark)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(runtime.displayName)
            Spacer()
            switch status?.state {
            case .signedOut:
                Button("Đăng nhập") { launchFailed = !SignInLauncher.open(status?.signInCommand ?? []) }
                    .accessibilityLabel("Đăng nhập \(runtime.displayName)")
            case .notInstalled:
                Button("Cài đặt") { openURL(CLICheckText.installPage(runtime)) }
                    .accessibilityLabel("Cài đặt \(runtime.displayName)")
            case .unknown:
                Button("Kiểm tra lại") { Task { await model.check(refresh: true) } }
                    .disabled(model.checking)
            case .ready: Text("Sẵn sàng").foregroundStyle(Palette.secondaryText)
            case nil: Text("Đang chuẩn bị…").foregroundStyle(Palette.secondaryText)
            }
        }
        .frame(minHeight: 24)
    }
}
