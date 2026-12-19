import SwiftUI

/// What the main window shows when the app launches.
public enum LaunchStart: Equatable {
    /// Development launch variables name a project or run: open it in a Rust Core window.
    case launchVariables
    /// The sample preview, for builds that ship it.
    case sample
    /// No sample: ask for a project folder. Used by the internal beta.
    case projectPicker

    /// Bundle ID of the internal beta build (`native/scripts/beta.py`).
    public static let betaBundleID = "dev.omni.native.beta"
    /// How a beta tester starts Core, shown where the app cannot connect.
    public static let betaCoreHint = "Core chưa chạy? Mở Terminal, chạy lệnh dưới đây rồi bấm Thử lại:\n\"$HOME/Library/Application Support/OmniNative/Beta/omni-beta\" start --no-open"

    public static func resolve(bundleID: String?, environment: [String: String]) -> LaunchStart {
        if environment["OMNI_NATIVE_PROJECT"] != nil || environment["OMNI_NATIVE_RUN_ID"] != nil { return .launchVariables }
        return bundleID == betaBundleID ? .projectPicker : .sample
    }

    public static var current: LaunchStart {
        resolve(bundleID: Bundle.main.bundleIdentifier, environment: ProcessInfo.processInfo.environment)
    }
}

/// The beta's first window: no sample data, only a way to open a project folder.
/// Presents the folder picker once on appear; the button stays for a cancelled picker.
public struct ProjectStartView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var presented = false
    private let presentsPicker: Bool

    /// - Parameter presentsPicker: false in tests and previews, which must not open a panel.
    public init(presentsPicker: Bool = true) {
        self.presentsPicker = presentsPicker
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.inspectorBlock) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                Text("Omni").font(.largeTitle).bold()
                Text("Chọn thư mục dự án để bắt đầu. Omni kết nối Rust Core cục bộ trên máy này; không có gì chạy cho đến khi bạn tạo run.")
                    .foregroundStyle(Palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(LaunchStart.betaCoreHint)
                .textSelection(.enabled)
                .font(.callout)
                .foregroundStyle(Palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Mở dự án…", action: choose)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(28)
        .frame(width: 500)
        .task {
            guard presentsPicker, !presented else { return }
            presented = true
            choose()
        }
    }

    private func choose() {
        ProjectWindow.choose { url in
            openWindow(id: ProjectWindow.id, value: url)
            dismissWindow(id: "main")
        }
    }
}
