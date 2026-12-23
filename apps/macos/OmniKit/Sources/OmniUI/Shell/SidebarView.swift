import OmniCore
import SwiftUI

/// Conversations and handed-over work of the open project. The sample lists its run and its settings.
struct SidebarView: View {
    let model: AppModel
    let projectName: String
    var workspace: WorkspaceModel?
    @Binding var selection: SidebarItem?
    var openSettings: (SettingsPage?) -> Void = { _ in }
    @State private var showsSearch = false
    @State private var showsAllThreads = false
    @State private var showsAllRuns = false
    @State private var startingCore = false

    /// Rows a section shows before "Xem tất cả".
    nonisolated static let shortList = 8

    /// The first rows, plus the open one when it is further down.
    nonisolated static func shown<ID: Equatable>(_ ids: [ID], all: Bool, keep: ID?) -> [ID] {
        guard !all, ids.count > shortList else { return ids }
        let first = Array(ids.prefix(shortList))
        guard let keep, ids.contains(keep), !first.contains(keep) else { return first }
        return first + [keep]
    }

    var body: some View {
        List(selection: $selection) {
            if let workspace {
                if workspace.supportsDiscovery {
                    Label("Cuộc trò chuyện mới", systemImage: "square.and.pencil").tag(SidebarItem.newChat)
                    if let discovery = workspace.discovery { threads(discovery) }
                }
                runs(workspace)
                // The footer reports a lost Core, with the button that brings it back.
                if !workspace.coreIsDown, let error = workspace.readError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Tone.error.text).font(.callout).help(error)
                }
            } else {
                Section(projectName) {
                    if let run = model.run {
                        Label(RunTitle.short(run.goal), systemImage: RunWindow.runSymbol(for: model.tasks))
                            .lineLimit(2)
                            .badge(model.needsYou.count)
                            .tag(SidebarItem.run(run.id))
                    }
                }
                Section("Cấu hình") {
                    Label("Đội & preset", systemImage: "person.3").tag(SidebarItem.team)
                    Label("Skills, MCP & plugin", systemImage: "puzzlepiece.extension").tag(SidebarItem.extensions)
                    Label("Nhà cung cấp", systemImage: "server.rack").tag(SidebarItem.providers)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let workspace { footer(workspace) } else { CoreStatusFooter(connection: model.store.connection) }
        }
    }

    // MARK: Conversations

    @ViewBuilder
    private func threads(_ discovery: DiscoverySession) -> some View {
        let open: Int64? = if case .thread(let id) = selection { id } else { nil }
        let visible = Set(Self.shown(discovery.threads.map(\.thread), all: showsAllThreads || showsSearch, keep: open))
        Section {
            if showsSearch { search(discovery) }
            ForEach(discovery.threads.filter { visible.contains($0.thread) }) { item in
                Text(item.title ?? "Trò chuyện #\(item.thread)")
                    .lineLimit(1)
                    .help(item.title ?? "")
                    .tag(SidebarItem.thread(item.thread))
            }
            if discovery.threads.isEmpty {
                Text(showsSearch ? "Không tìm thấy." : "Chưa có cuộc trò chuyện nào.")
                    .font(.callout).foregroundStyle(Palette.secondaryText)
            }
            if visible.count < discovery.threads.count {
                more("Xem tất cả", hint: "Xem tất cả cuộc trò chuyện") { showsAllThreads = true }
            } else if !discovery.threadsComplete, !discovery.threads.isEmpty {
                more("Tải thêm", hint: "Tải thêm cuộc trò chuyện") { Task { await discovery.loadMoreThreads() } }
            }
        } header: {
            HStack {
                Text("Trò chuyện")
                Spacer()
                if discovery.supportsThreadLibrary {
                    Button("Tìm cuộc trò chuyện", systemImage: "magnifyingglass") {
                        showsSearch.toggle()
                        guard !showsSearch, !discovery.threadSearchQuery.isEmpty || discovery.showArchivedThreads else { return }
                        discovery.threadSearchQuery = ""
                        discovery.showArchivedThreads = false
                        Task { await discovery.searchThreads() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .help(showsSearch ? "Đóng tìm kiếm" : "Tìm cuộc trò chuyện")
                }
            }
        }
    }

    private func search(_ discovery: DiscoverySession) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            TextField("Tìm theo tên hoặc nội dung", text: Binding { discovery.threadSearchQuery } set: { discovery.threadSearchQuery = $0 })
                .textFieldStyle(.roundedBorder)
                .onSubmit { Task { await discovery.searchThreads() } }
                .accessibilityLabel("Tìm cuộc trò chuyện")
            Toggle("Đã lưu trữ", isOn: Binding { discovery.showArchivedThreads } set: { value in
                discovery.showArchivedThreads = value
                Task { await discovery.searchThreads() }
            })
            .toggleStyle(.checkbox)
        }
        .font(.callout)
        .padding(.vertical, 2)
    }

    // MARK: Handed-over work

    @ViewBuilder
    private func runs(_ workspace: WorkspaceModel) -> some View {
        let open: Int64? = if case .run(let id) = selection { Int64(id) } else { nil }
        ForEach(workspace.groups, id: \.project) { group in
            let isCurrent = group.project == workspace.canonicalProject
            let visible = Set(Self.shown(group.runs.map(\.id), all: showsAllRuns, keep: open))
            Section(isCurrent ? "Việc đã giao" : URL(filePath: group.project).lastPathComponent) {
                ForEach(group.runs.filter { visible.contains($0.id) }) { summary in
                    row(summary).tag(SidebarItem.run(String(summary.id)))
                }
                if visible.count < group.runs.count {
                    more("Xem tất cả", hint: "Xem tất cả việc đã giao") { showsAllRuns = true }
                } else if isCurrent, !workspace.historyComplete {
                    more("Tải thêm", hint: "Tải thêm việc đã giao") { Task { await workspace.loadHistory() } }
                }
            }
        }
    }

    private func more(_ title: String, hint: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.link).accessibilityLabel(hint)
    }

    // MARK: Footer

    private func footer(_ workspace: WorkspaceModel) -> some View {
        let attention = CLICheckText.needsAttention(workspace.cliStatus, preset: workspace.presetRuntimes)
        return VStack(alignment: .leading, spacing: 0) {
            // A working connection needs no words.
            if workspace.coreIsDown || model.store.connection != .connected {
                CoreStatusFooter(connection: workspace.coreIsDown ? .offline(reason: "") : model.store.connection)
                if let starter = CoreStarter.forThisApp {
                    Button(startingCore ? "Đang khởi động…" : "Khởi động lại Core") {
                        startingCore = true
                        Task {
                            try? await starter.start()
                            await workspace.refreshHistory()
                            startingCore = false
                        }
                    }
                    .disabled(startingCore)
                    .padding(.horizontal, Metrics.lg)
                }
            }
            Button { openSettings(attention ? .cli : nil) } label: {
                HStack {
                    Label("Cài đặt", systemImage: "gearshape")
                    Spacer()
                    if attention {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Tone.attention.mark)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Metrics.lg)
            .padding(.vertical, Metrics.md)
            .help(attention ? "Có CLI chưa sẵn sàng (⌘,)" : "Đội, CLI, skill và công cụ (⌘,)")
            .accessibilityHint(attention ? "Có CLI chưa sẵn sàng" : "")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ summary: CoreIPC.Summary) -> some View {
        // The displayed run uses the live status; other rows use the history page.
        let live = model.desktop.flatMap { $0.run.id == String(summary.id) ? $0.status : nil }
        let status = RunStatus(live ?? summary.status, waiting: workspace?.waits(run: summary.id) == true)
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
