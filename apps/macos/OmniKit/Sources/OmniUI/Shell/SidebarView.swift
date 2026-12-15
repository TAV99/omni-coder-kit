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
                if workspace?.client.supportsMemory == true {
                    Label("Ghi chú dự án", systemImage: "note.text").tag(SidebarItem.memory)
                }
                Label("Nhà cung cấp", systemImage: "server.rack").tag(SidebarItem.providers)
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
                Text("Chưa có run nào.").foregroundStyle(Palette.secondaryText)
            }
        }
        ForEach(groups, id: \.project) { group in
            Section(URL(filePath: group.project).lastPathComponent) {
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
