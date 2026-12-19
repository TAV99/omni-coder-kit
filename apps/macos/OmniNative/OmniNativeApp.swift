import AppKit
import OmniMock
import OmniUI
import SwiftUI

@main
struct OmniNativeApp: App {
    private let start = LaunchStart.current
    /// Nil outside the beta build.
    private let updater = BetaUpdater.forThisApp()
    @State private var session: MockSession? = LaunchStart.current == .sample ? MockSession() : nil
    @State private var config = ConfigModel(preset: AtlasStore.squadWeb, providers: AtlasStore.providers,
                                            skillNames: AtlasStore.skillNames, mcpNames: AtlasStore.mcpNames,
                                            pluginNames: AtlasStore.pluginNames, issues: AtlasStore.extensionIssues)

    init() {
        if let updater { UpdatePrompt.scheduleLaunchCheck(updater) }
    }

    var body: some Scene {
        WindowGroup("Omni", id: "main") {
            if let session {
                RunWindow(model: session.model, projectName: AtlasStore.projectName, sampleLabel: AtlasStore.sampleLabel, preset: AtlasStore.squadWeb, config: config)
                    .id(session.generation)
            } else if start == .projectPicker {
                ProjectStartView()
            } else { RustWindow() }
        }
        // A real Rust Core window per opened folder. Previews never share these windows.
        WindowGroup("Omni", id: ProjectWindow.id, for: URL.self) { $project in
            if let project { RustWindow(project: project) }
        }

        .commands {
            RunCommands()
            if let updater {
                CommandGroup(after: .appInfo) {
                    Button("Kiểm tra cập nhật…") {
                        Task { await UpdatePrompt.check(updater, quietly: false) }
                    }
                }
            }
            #if DEBUG
            if let session { DebugCommands(session: session) }
            #endif
        }

        Window("Chào mừng đến với Omni", id: "welcome") {
            if let session { WelcomeContent(session: session) }
        }
        .windowResizability(.contentSize)

        Settings {
            if session != nil {
                ProvidersView(config: config)
                    .frame(width: 560, height: 620)
            }
        }
    }
}

/// The welcome window, wired to the mock session.
private struct WelcomeContent: View {
    let session: MockSession
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        WelcomeView(connection: session.model.store.connection, providers: AtlasStore.providers) {
            session.restart(scenario: .atlasMain)
            openWindow(id: "main")
            dismissWindow(id: "welcome")
        } openProject: {
            ProjectWindow.choose { url in
                openWindow(id: ProjectWindow.id, value: url)
                dismissWindow(id: "welcome")
            }
        }
    }
}
