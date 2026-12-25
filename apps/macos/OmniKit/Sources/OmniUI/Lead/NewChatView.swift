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

/// Where the next message goes, as quiet menus inside the message box: chat or team, and the CLI. A new conversation also has its project.
struct ChatSetupChips: View {
    let workspace: WorkspaceModel
    @Bindable var session: DiscoverySession
    var openSettings: (SettingsPage) -> Void = { _ in }
    /// The team is at work on this run, so there is nothing to hand over yet.
    var activeRun: Int64?
    @State private var team: String?
    @State private var picksLead = false

    /// Longer names are cut: a menu asks for its whole label and would push the window wider.
    private static let maxName: CGFloat = 130

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(isCompact: false)
            row(isCompact: true)
        }
        .font(.callout)
        .foregroundStyle(Palette.secondaryText)
        .task(id: workspace.canonicalProject) { team = ChatDefaults.load(project: workspace.canonicalProject)?.team }
    }

    /// A narrow box keeps what the person chooses here and shows the project, named above it, as an icon.
    private func row(isCompact: Bool) -> some View {
        HStack(spacing: Metrics.md) {
            if session.threadID == nil {
                if isCompact { projectMenu.labelStyle(.iconOnly) } else { projectMenu }
            }
            if session.offersDestination { destinationMenu }
            if showsTeam { teamMenu }
            Spacer(minLength: 0)
            if session.threadID == nil || session.supportsLeadChange {
                leadButton
            } else {
                name(DiscoveryText.leadLine(session.nextLead), max: 160)
            }
        }
    }

    private func name(_ text: String, max width: CGFloat = maxName) -> some View {
        AtMost(width: width) { Text(text).lineLimit(1).truncationMode(.middle) }
    }

    /// Before a Core that can answer directly, every conversation was on its way to a team.
    private var showsTeam: Bool {
        guard workspace.supportsTeamAssembly else { return false }
        return session.offersDestination ? session.destination == .team : session.threadID == nil
    }

    private var destinationMenu: some View {
        let blocked = ConversationText.destinationIsFixed(isPending: session.isPending, activeRun: activeRun)
        return Menu {
            Picker("Gửi tới", selection: $session.destination) {
                Text("Trò chuyện").tag(DiscoverySession.Destination.chat)
                Text("Đội làm").tag(DiscoverySession.Destination.team)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(session.destination == .team ? "Đội làm" : "Trò chuyện",
                  systemImage: session.destination == .team ? "person.2" : "bubble.left").lineLimit(1)
        }
        .chip()
        .disabled(blocked != nil)
        .help(blocked ?? "Trò chuyện với một CLI, hoặc soạn việc để giao cho đội")
        .accessibilityLabel("Gửi tới: \(session.destination == .team ? "đội" : "trò chuyện")")
        // Setting a team up is only asked of someone who wants one.
        .onChange(of: session.destination) { _, destination in
            if destination == .team, workspace.teams.isEmpty { openSettings(.team) }
        }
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
            Label { name(workspace.projectName) } icon: { Image(systemName: "folder") }
        }
        .chip()
        .help(workspace.canonicalProject)
        .accessibilityLabel("Dự án: \(workspace.projectName)")
    }

    private var teamMenu: some View {
        Menu {
            Button("Đội tự chọn") { save(team: nil) }
            ForEach(workspace.teams, id: \.self) { name in
                Button(name) { pick(team: name) }
            }
            Divider()
            Button("Quản lý đội…") { openSettings(.team) }
        } label: {
            // "Đội làm" beside it already has the icon.
            name(shownTeam ?? "Đội tự chọn", max: 110)
        }
        .chip()
        .help("Đội sẽ làm khi bạn giao việc.")
        .accessibilityLabel("Đội: \(shownTeam ?? "tự chọn")")
    }

    /// A team deleted since it was picked no longer counts.
    private var shownTeam: String? { team.flatMap { workspace.teams.contains($0) ? $0 : nil } }

    private var leadButton: some View {
        Button { picksLead = true } label: {
            HStack(spacing: Metrics.xs) {
                name(DiscoveryText.leadLine(session.nextLead), max: 160)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(DiscoveryText.leadLine(session.nextLead)): CLI và model trả lời cuộc trò chuyện này")
        .disabled(session.isPending)
        .accessibilityLabel("CLI: \(DiscoveryText.leadLine(session.nextLead))")
        .popover(isPresented: $picksLead, arrowEdge: .bottom) { leadPicker }
    }

    private var leadPicker: some View {
        Form {
            Picker("CLI", selection: Binding { lead.provider } set: { change(.init(provider: $0, model: "")) }) {
                ForEach(Runtime.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            CatalogModelPicker(
                title: "Model", runtime: lead.provider,
                model: Binding { lead.model.isEmpty ? nil : lead.model }
                    set: { change(.init(provider: lead.provider, model: $0 ?? "", effort: lead.effort)) },
                effort: Binding { lead.effort.isEmpty ? nil : lead.effort }
                    set: { change(.init(provider: lead.provider, model: lead.model, effort: $0 ?? "")) },
                workspace: workspace)
        }
        .formStyle(.grouped)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var lead: CoreIPC.LeadRequirement { session.nextLead }

    /// Read again on each set: the model picker sets the model and the effort one after the other.
    private func change(_ lead: CoreIPC.LeadRequirement) {
        session.pick(lead)
        // Only a new conversation starts from the saved CLI.
        if session.threadID == nil { save(team: session.supportsTeamLeadChoice ? team : nil) }
    }

    /// Before Core let the Lead be chosen, it refused a conversation led by another CLI than the team's.
    private func pick(team name: String) {
        guard !session.supportsTeamLeadChoice else { save(team: name); return }
        Task {
            guard let lead = ChatDefaults.lead(of: await workspace.team(named: name)) else { return }
            session.use(lead)
            save(team: name)
        }
    }

    private func save(team name: String?) {
        team = name
        let saved = ChatDefaults.load(project: workspace.canonicalProject)?.lead
        ChatDefaults(lead: session.threadID == nil ? session.selectedLead : saved ?? session.nextLead, team: name)
            .save(project: workspace.canonicalProject)
    }
}

/// As wide as its content, up to a limit. A frame with a maximum width always takes the whole of it.
struct AtMost: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(.init(width: min(proposal.width ?? width, width), height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

private extension View {
    /// A menu that reads as text beside the message.
    func chip() -> some View {
        menuStyle(.button).buttonStyle(.plain)
    }
}
