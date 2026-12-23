import OmniCore
import SwiftUI

/// Settings of a real project, outside the chat window.
enum SettingsPage: String, Identifiable, Sendable {
    case team, cli, extensions, tools, memory, privacy

    var id: Self { self }

    var title: String {
        switch self {
        case .team: "Đội"
        case .cli: "CLI và model"
        case .extensions: "Skill và plugin"
        case .tools: "Công cụ MCP"
        case .memory: "Ghi chú dự án"
        case .privacy: "Quyền riêng tư"
        }
    }

    var symbol: String {
        switch self {
        case .team: "person.3"
        case .cli: "terminal"
        case .extensions: "puzzlepiece.extension"
        case .tools: "wrench.and.screwdriver"
        case .memory: "note.text"
        case .privacy: "hand.raised"
        }
    }

    /// Pages the connected Core can serve.
    static func pages(gateway: Bool, memory: Bool, reading: Bool) -> [SettingsPage] {
        [.team, .cli, .extensions] + (gateway ? [.tools] : []) + (memory ? [.memory] : []) + (reading ? [.privacy] : [])
    }

    static func pages(_ client: RustCoreClient) -> [SettingsPage] {
        pages(gateway: client.supportsMCPGateway, memory: client.supportsMemory,
              reading: client.supportsDiscovery && client.supportsProjectRead)
    }
}

/// What the settings window shows. It follows the project window used last.
@Observable
@MainActor
final class SettingsRouter {
    static let shared = SettingsRouter()

    var workspace: WorkspaceModel?
    var page = SettingsPage.team
    var team: String?
    /// The Lead a new team must keep, when a conversation asked for one.
    var lead: CoreIPC.LeadRequirement?

    func show(_ page: SettingsPage, of workspace: WorkspaceModel, team: String? = nil, lead: CoreIPC.LeadRequirement? = nil) {
        self.workspace = workspace
        self.page = page
        self.lead = lead
        if page == .team, team != nil || lead != nil { self.team = team }
    }
}

/// The one settings window (⌘,).
public struct SettingsWindow<Fallback: View>: View {
    @State private var router = SettingsRouter.shared
    private let fallback: Fallback

    /// - Parameter fallback: shown while no real project is open, such as the sample's settings.
    public init(@ViewBuilder fallback: () -> Fallback) {
        self.fallback = fallback()
    }

    public var body: some View {
        if let workspace = router.workspace {
            NavigationSplitView {
                List(selection: Binding { Optional(router.page) } set: { if let page = $0 { router.page = page } }) {
                    ForEach(SettingsPage.pages(workspace.client)) { page in
                        Label(page.title, systemImage: page.symbol).tag(page)
                    }
                }
                .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
            } detail: {
                page(workspace)
                    .id(ObjectIdentifier(workspace))
                    .navigationTitle(router.page.title)
                    .navigationSubtitle(workspace.projectName)
            }
            .frame(minWidth: 760, minHeight: 520)
        } else {
            fallback
        }
    }

    @ViewBuilder
    private func page(_ workspace: WorkspaceModel) -> some View {
        switch router.page {
        case .team: CoreTeamView(workspace: workspace, selection: $router.team, lead: router.lead)
        case .cli:
            if workspace.client.supportsCLICheck { CLICheckView(workspace: workspace) } else { CoreProvidersView(workspace: workspace) }
        case .extensions:
            if workspace.client.health.supports("v1.extensions") {
                CoreExtensionsView(workspace: workspace)
            } else {
                unsupported("Core này chưa có kho skill, MCP và plugin.")
            }
        case .tools: MCPSettingsView(client: workspace.client, project: workspace.canonicalProject).id(workspace.canonicalProject)
        case .memory:
            if let memory = workspace.memory {
                ProjectNotesView(workspace: workspace, memory: memory)
            } else {
                unsupported("Core này chưa có ghi chú dự án.")
            }
        case .privacy:
            if let session = workspace.discovery, session.supportsProjectRead {
                PrivacySettingsView(session: session)
            } else {
                unsupported("Core này chưa đọc được tệp dự án khi trò chuyện.")
            }
        }
    }

    private func unsupported(_ reason: String) -> some View {
        ContentUnavailableView("Chưa hỗ trợ", systemImage: "questionmark.square.dashed", description: Text(reason))
    }
}

/// Scene ID, readable without naming the window's fallback type.
public enum SettingsWindowID {
    public static let value = "settings"
}

/// Replaces the system Settings item so ⌘, opens the settings window.
public struct SettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Cài đặt…") { openWindow(id: SettingsWindowID.value) }
                .keyboardShortcut(",")
        }
    }
}
