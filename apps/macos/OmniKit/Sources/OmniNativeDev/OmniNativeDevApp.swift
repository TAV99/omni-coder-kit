import OmniMock
import OmniUI
import SwiftUI

/// `swift run OmniNativeDev [scenario]` opens the app against the mock without Xcode.
@main
struct OmniNativeDevApp: App {
    @State private var model: AppModel?
    @State private var config = ConfigModel(preset: AtlasStore.squadWeb, providers: AtlasStore.providers,
                                            skillNames: AtlasStore.skillNames, mcpNames: AtlasStore.mcpNames,
                                            pluginNames: AtlasStore.pluginNames, issues: AtlasStore.extensionIssues)

    init() {
        if RustWindow.enabled { _model = State(initialValue: nil); return }
        let name = CommandLine.arguments.dropFirst().first.flatMap(ScenarioName.init(rawValue:)) ?? .atlasMain
        let core = MockCore(scenario: name, speed: .normal)
        _model = State(initialValue: AppModel(core: core))
        Task { await core.start() }
    }

    var body: some Scene {
        WindowGroup("Omni", id: ProjectWindow.mainID) {
            if let model {
                RunWindow(model: model, projectName: AtlasStore.projectName, sampleLabel: AtlasStore.sampleLabel, preset: AtlasStore.squadWeb, config: config)
            } else { RustWindow() }
        }
        WindowGroup("Omni", id: ProjectWindow.id, for: URL.self) { $project in
            if let project { RustWindow(project: project) }
        }
        .commands {
            RunCommands()
            SettingsCommands()
        }
        Window("Cài đặt", id: SettingsWindowID.value) {
            SettingsWindow { Text("Mở một dự án trước.").padding() }
        }
    }
}
