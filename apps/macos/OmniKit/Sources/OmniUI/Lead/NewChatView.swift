import OmniCore
import SwiftUI

/// A conversation that does not exist yet: a question, a message box and what it will use.
/// Sending the first message opens the conversation.
struct NewChatView: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    let canSendCommands: Bool
    var openSettings: (SettingsPage) -> Void = { _ in }

    var body: some View {
        VStack(spacing: Metrics.sm) {
            Spacer(minLength: 0)
            Text("Hôm nay làm gì với \(workspace.projectName)?")
                .font(.title).bold()
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Metrics.contentPadding)
            DiscoveryComposer(session: session, canSendCommands: canSendCommands) {
                ChatSetupChips(workspace: workspace, session: session, openSettings: openSettings)
            }
            if let warning = ChatDefaults.warning(session.selectedProvider, status: workspace.cliStatus) {
                HStack(spacing: Metrics.sm) {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.attention.text)
                    Button("Mở Cài đặt") { openSettings(.cli) }.buttonStyle(.link)
                }
                .font(.callout)
            }
            Spacer(minLength: 0)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The pick is saved as it is made, so reading it again never undoes the person's choice.
        .task(id: ReadyKey(project: workspace.canonicalProject, checkedAt: workspace.cliStatus?.checkedAt)) {
            let saved = ChatDefaults.load(project: workspace.canonicalProject)
            session.use(ChatDefaults.lead(saved: saved?.lead, status: workspace.cliStatus))
        }
    }

    private struct ReadyKey: Equatable {
        let project: String
        let checkedAt: Int64?
    }
}

/// Project, team and Lead CLI of the next conversation, as quiet menus inside the message box.
struct ChatSetupChips: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    var openSettings: (SettingsPage) -> Void = { _ in }
    @State private var team: String?
    @State private var picksLead = false

    var body: some View {
        HStack(spacing: Metrics.md) {
            projectMenu
            if workspace.supportsTeamAssembly { teamMenu }
            Spacer(minLength: 0)
            leadButton
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
        .task(id: workspace.canonicalProject) { team = ChatDefaults.load(project: workspace.canonicalProject)?.team }
    }

    private var projectMenu: some View {
        Menu {
            ForEach(workspace.otherProjects) { row in
                Button(URL(filePath: row.project).lastPathComponent) {
                    Task { await workspace.open(project: URL(filePath: row.project, directoryHint: .isDirectory)) }
                }
            }
            if !workspace.otherProjects.isEmpty { Divider() }
            Button("Mở thư mục khác…") {
                ProjectWindow.choose { url in Task { await workspace.open(project: url) } }
            }
        } label: {
            Label(workspace.projectName, systemImage: "folder").lineLimit(1).truncationMode(.middle)
        }
        .chip()
        .help(workspace.canonicalProject)
        .accessibilityLabel("Dự án: \(workspace.projectName)")
    }

    private var teamMenu: some View {
        Menu {
            Button("Đội tự chọn") { pick(team: nil) }
            ForEach(workspace.teams, id: \.self) { name in
                Button(name) { pick(team: name) }
            }
            Divider()
            Button("Quản lý đội…") { openSettings(.team) }
        } label: {
            Label(shownTeam ?? "Đội tự chọn", systemImage: "person.2").lineLimit(1)
        }
        .chip()
        .help("Đội sẽ làm khi bạn giao việc. Trò chuyện chỉ dùng Lead.")
        .accessibilityLabel("Đội: \(shownTeam ?? "tự chọn")")
    }

    /// A team deleted since it was picked no longer counts.
    private var shownTeam: String? { team.flatMap { workspace.teams.contains($0) ? $0 : nil } }

    private var leadButton: some View {
        Button { picksLead = true } label: {
            HStack(spacing: Metrics.xs) {
                Text(DiscoveryText.leadLine(session.selectedLead)).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("CLI và model trả lời cuộc trò chuyện này")
        .accessibilityLabel("Lead: \(DiscoveryText.leadLine(session.selectedLead))")
        .popover(isPresented: $picksLead, arrowEdge: .bottom) { leadPicker }
    }

    private var leadPicker: some View {
        Form {
            Picker("CLI", selection: Binding { session.selectedProvider } set: { provider in
                session.use(.init(provider: provider, model: ""))
                save(team: nil)
            }) {
                ForEach(Runtime.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            CatalogModelPicker(
                title: "Model", runtime: session.selectedProvider,
                model: Binding { session.selectedModel.isEmpty ? nil : session.selectedModel }
                    set: { session.selectedModel = $0 ?? ""; save(team: nil) },
                effort: Binding { session.selectedEffort.isEmpty ? nil : session.selectedEffort }
                    set: { session.selectedEffort = $0 ?? ""; save(team: nil) },
                workspace: workspace)
        }
        .formStyle(.grouped)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// A team keeps its own Lead, and Core refuses a conversation led by another one.
    private func pick(team name: String?) {
        guard let name else { save(team: nil); return }
        Task {
            guard let lead = ChatDefaults.lead(of: await workspace.team(named: name)) else { return }
            session.use(lead)
            save(team: name)
        }
    }

    private func save(team name: String?) {
        team = name
        ChatDefaults(lead: session.selectedLead, team: name).save(project: workspace.canonicalProject)
    }
}

private extension View {
    /// A menu that reads as text beside the message.
    func chip() -> some View {
        menuStyle(.button).buttonStyle(.plain)
    }
}
