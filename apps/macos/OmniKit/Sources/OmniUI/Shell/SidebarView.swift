import OmniCore
import SwiftUI

/// Project, its runs, and the squad settings. A real window lists Core history by project.
struct SidebarView: View {
    let model: AppModel
    let projectName: String
    var workspace: WorkspaceModel?
    @Binding var selection: SidebarItem?

    var body: some View {
        List(selection: $selection) {
            if let workspace {
                history(workspace)
            } else {
                Section(projectName) {
                    if let run = model.run {
                        Label(RunTitle.short(run.goal), systemImage: RunWindow.runSymbol(for: model.tasks))
                            .lineLimit(2)
                            .badge(model.needsYou.count)
                            .tag(SidebarItem.run(run.id))
                    }
                }
            }
            Section("Cấu hình") {
                Label("Đội & preset", systemImage: "person.3").tag(SidebarItem.team)
                Label("Skills, MCP & plugin", systemImage: "puzzlepiece.extension").tag(SidebarItem.extensions)
                if workspace?.client.supportsMCPGateway == true {
                    Label("Công cụ MCP", systemImage: "wrench.and.screwdriver").tag(SidebarItem.tools)
                }
                if workspace?.client.supportsMemory == true {
                    Label("Ghi chú dự án", systemImage: "note.text").tag(SidebarItem.memory)
                }
                if let workspace, workspace.client.supportsCLICheck {
                    Label {
                        Text("Kiểm tra CLI")
                    } icon: {
                        Image(systemName: CLICheckText.needsAttention(workspace.cliStatus, preset: workspace.presetRuntimes)
                              ? "exclamationmark.triangle.fill" : "checkmark.shield")
                            .foregroundStyle(CLICheckText.needsAttention(workspace.cliStatus, preset: workspace.presetRuntimes)
                                             ? Tone.attention.mark : Color.accentColor)
                    }
                    .tag(SidebarItem.providers)
                    .accessibilityHint(CLICheckText.needsAttention(workspace.cliStatus, preset: workspace.presetRuntimes)
                                       ? "Có CLI chưa sẵn sàng" : "")
                } else {
                    Label("Nhà cung cấp", systemImage: "server.rack").tag(SidebarItem.providers)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CoreStatusFooter(connection: model.store.connection)
        }
    }

    @ViewBuilder
    private func history(_ workspace: WorkspaceModel) -> some View {
        let groups = workspace.groups
        if groups.first?.project != workspace.canonicalProject {
            Section(workspace.projectName) {
                if workspace.supportsDiscovery {
                    discoverySidebarRows(workspace)
                }
                Text("Chưa có run nào.").foregroundStyle(Palette.secondaryText)
            }
        }
        ForEach(groups, id: \.project) { group in
            Section(URL(filePath: group.project).lastPathComponent) {
                if group.project == workspace.canonicalProject, workspace.supportsDiscovery {
                    discoverySidebarRows(workspace)
                }
                ForEach(group.runs) { summary in
                    row(summary).tag(SidebarItem.run(String(summary.id)))
                }
            }
        }
        if !workspace.historyComplete && !workspace.history.isEmpty {
            Button("Tải thêm lịch sử") { Task { await workspace.loadHistory() } }
                .buttonStyle(.link)
        }
        let others = workspace.otherProjects
        if !others.isEmpty {
            Section("Dự án khác") {
                ForEach(others) { row in
                    projectRow(row).tag(SidebarItem.run(String(row.lastId)))
                }
                if !workspace.projectsComplete {
                    Button("Tải thêm dự án") { Task { await workspace.loadProjects() } }
                        .buttonStyle(.link)
                }
            }
        }
        if let error = workspace.readError {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text).font(.callout)
        }
    }

    /// Lead P4: project-scoped discovery entry with thread search, archive toggle and quick thread selection.
    @ViewBuilder
    private func discoverySidebarRows(_ workspace: WorkspaceModel) -> some View {
        let activeCount = workspace.discovery?.threads.count ?? 0
        Label("Trao đổi với Lead", systemImage: "bubble.left.and.bubble.right")
            .badge(activeCount)
            .tag(SidebarItem.discovery)
        if let discovery = workspace.discovery, discovery.supportsThreadLibrary {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                HStack(spacing: Metrics.xs) {
                    TextField("Tìm hội thoại dự án…", text: Binding(
                        get: { discovery.threadSearchQuery },
                        set: { discovery.threadSearchQuery = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .onSubmit { Task { await discovery.searchThreads() } }
                    .accessibilityLabel("Tìm kiếm hội thoại trong dự án hiện tại")
                    Button {
                        Task { await discovery.searchThreads() }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .help("Tìm kiếm theo tên hoặc nội dung hội thoại của dự án hiện tại.")
                }
                Toggle("Hiện đã lưu trữ", isOn: Binding(
                    get: { discovery.showArchivedThreads },
                    set: { value in
                        discovery.showArchivedThreads = value
                        Task { await discovery.searchThreads() }
                    }
                ))
                .font(.caption)
                .toggleStyle(.checkbox)
            }
            .padding(.vertical, 2)
        }
    }

    /// Selecting a project opens its latest run; that project's history follows.
    private func projectRow(_ row: CoreIPC.ProjectRow) -> some View {
        let status = RunStatus(row.status)
        return VStack(alignment: .leading, spacing: 2) {
            Text(URL(filePath: row.project).lastPathComponent).lineLimit(1)
            HStack(spacing: Metrics.xs) {
                Image(systemName: status.symbol).foregroundStyle(status.tone.mark)
                Text(status.title).foregroundStyle(status.tone.text)
                Text("· \(row.runCount) run\(row.activeId != nil ? " · có run đang chạy" : "")").foregroundStyle(Palette.secondaryText)
            }
            .font(.caption)
        }
        .help(row.project)
        .accessibilityElement(children: .combine)
    }

    private func row(_ summary: CoreIPC.Summary) -> some View {
        // The displayed run uses the live status; other rows use the history page.
        let live = model.desktop.flatMap { $0.run.id == String(summary.id) ? $0.status : nil }
        let status = RunStatus(live ?? summary.status)
        return VStack(alignment: .leading, spacing: 2) {
            Text(RunTitle.short(summary.goal)).lineLimit(2)
            HStack(spacing: Metrics.xs) {
                Image(systemName: status.symbol).foregroundStyle(status.tone.mark)
                Text(status.title).foregroundStyle(status.tone.text)
                Text("· #\(summary.id)\(summary.rehearsal ? " · diễn tập" : "")\(summary.parent.map { " · chạy lại từ #\($0)" } ?? "")")
                    .foregroundStyle(Palette.secondaryText)
            }
            .font(.caption)
        }
        .accessibilityElement(children: .combine)
    }
}
