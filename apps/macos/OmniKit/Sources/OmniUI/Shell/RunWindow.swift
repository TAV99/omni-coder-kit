import AppKit
import OmniCore
import SwiftUI

/// The main window: sidebar, the selected run or settings page, and the inspector.
public struct RunWindow: View {
    @Bindable var model: AppModel
    let projectName: String
    let sampleLabel: String?
    let preset: Preset?
    let config: ConfigModel?
    /// Present only for a real Rust Core window. Previews keep the sample data and mock commands.
    let workspace: WorkspaceModel?
    @State private var selection: SidebarItem?
    @State private var tab = RunTab.tasks
    @State private var showsInspector = true
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var isCompact = false
    @State private var chatColumn = Metrics.contentMaxWidth
    @State private var hostWindow: NSWindow?
    @State private var searchText = ""
    @State private var selectedTaskID: String?
    /// Lifted from Tasks so a subagent card can open the graph.
    @State private var taskLayout = TaskLayout.list
    @State private var selectedLogID: UInt64?
    @State private var showsPalette = false
    @State private var showsNewRun = false
    @State private var newRunSeed: RunDraft?
    /// P14: a Lead draft the person is reviewing before a separate save.
    @State private var noteDraft: NoteEditing?
    @State private var selectedMember: String?
    @State private var extensionsTab = ExtensionsTab.skills
    @State private var selectedExtension: ExtensionItem?
    @State private var confirmsCancel = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appearsActive) private var appearsActive
    /// B2: the right pane of the AI Lead tab and the agent it shows in detail.
    @State private var leadPane = LeadPaneMode.subagents
    @State private var selectedAgent: String?

    /// - Parameter sampleLabel: shown in the subtitle when the project is sample data.
    public init(model: AppModel, projectName: String, sampleLabel: String? = nil, preset: Preset? = nil, config: ConfigModel? = nil,
                workspace: WorkspaceModel? = nil) {
        self.model = model
        self.workspace = workspace
        self.preset = preset
        self.config = config
        self.projectName = projectName
        self.sampleLabel = sampleLabel
        // A real project opens on a new conversation. An unfinished run takes over once it is read.
        let chats = workspace?.supportsDiscovery == true
        _selection = State(initialValue: chats ? .newChat : nil)
        _showsInspector = State(initialValue: !chats)
    }

    /// The right pane holds a run's decisions. Conversations keep it closed until asked for.
    nonisolated static func showsInspector(for selection: SidebarItem?) -> Bool {
        switch selection {
        case .newChat, .thread, .providers: false
        default: true
        }
    }

    private var isChatting: Bool {
        switch selection {
        case .newChat, .thread: true
        default: false
        }
    }

    private func openSettings(_ page: SettingsPage?, team: String? = nil, lead: CoreIPC.LeadRequirement? = nil) {
        guard let workspace else { return }
        SettingsRouter.shared.show(page ?? SettingsRouter.shared.page, of: workspace, team: team, lead: lead)
        openWindow(id: SettingsWindowID.value)
    }

    private nonisolated static func isCompact(_ proxy: GeometryProxy) -> Bool {
        proxy.size.width < Metrics.compactWindowWidth
    }

    private func setCompact(_ compact: Bool) {
        let wasCompact = isCompact
        isCompact = compact
        // A conversation has room beside the list, so only a run folds it away.
        if compact, isChatting { return }
        let target: NavigationSplitViewVisibility = compact ? .detailOnly : .all
        guard columns != target else { return }
        if let window = hostWindow {
            SidebarCollapseFix.apply(to: window)
            if wasCompact, !compact, !window.inLiveResize {
                let preserved = window.contentRect(forFrameRect: window.frame).size
                columns = target
                SidebarCollapseFix.preserveContentSize(of: window, size: preserved)
                return
            }
        }
        columns = target
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView(model: model, projectName: workspace?.projectName ?? projectName, workspace: workspace, selection: $selection,
                        openSettings: { openSettings($0) })
                .navigationSplitViewColumnWidth(min: 200, ideal: Metrics.sidebarWidth, max: 300)
                // macOS clips its own button while the sidebar slides in, and shows the overflow arrow at the
                // far right for a moment, which pushes the buttons there aside. `sidebarButton` stands in for it.
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
                .toolbar { ToolbarItem(placement: .navigation) { sidebarButton } }
                .inspector(isPresented: $showsInspector) {
                    inspector
                        .inspectorColumnWidth(min: 300, ideal: showsDiff ? Metrics.diffInspectorWidth : Metrics.inspectorWidth, max: 440)
                }
        }
        .navigationTitle(title)
        .navigationSubtitle(workspace?.projectName ?? (isRunSelected ? subtitle : selection == nil ? sampleLabel ?? "" : projectName))
        .toolbar { toolbar }
        .onChange(of: selection) { old, newSelection in
            // Clicking empty space in the list deselects its row; the window keeps showing something.
            guard newSelection != nil || workspace == nil else { selection = old; return }
            selectedAgent = nil
            let shows = Self.showsInspector(for: newSelection)
            if shows != Self.showsInspector(for: old) { showsInspector = shows }
            switch newSelection {
            case .newChat: workspace?.discovery?.startNew()
            case .thread(let id):
                if let discovery = workspace?.discovery, discovery.threadID != id { Task { await discovery.selectThread(id) } }
            default: break
            }
            // Picking a history row shows that run; Core restores its gate and dispatches nothing.
            if case .run(let id) = newSelection, id != model.run?.id, let workspace, let runID = Int64(id) {
                Task { await workspace.open(run: runID) }
            }
        }
        // The first message, a fork or another project changes the open conversation from inside.
        .onChange(of: workspace?.discovery?.threadID) { _, thread in
            guard isChatting else { return }
            selection = thread.map(SidebarItem.thread) ?? .newChat
        }
        .onChange(of: appearsActive, initial: true) { _, active in
            if let workspace, active || SettingsRouter.shared.workspace == nil { SettingsRouter.shared.workspace = workspace }
        }
        .onChange(of: runInView, initial: true) { _, run in workspace?.look(at: run) }
        .onChange(of: workspace?.runToShow, initial: true) { _, run in show(run) }
        // A run that ends while the question is open has nothing left to cancel.
        .onChange(of: model.desktop?.facts.isActive) { _, active in
            if active != true { confirmsCancel = false }
        }
        .confirmationDialog("Hủy run này?", isPresented: $confirmsCancel) {
            Button("Hủy run", role: .destructive) { Task { await model.controlRun(.cancel) } }
        } message: {
            Text("Core dừng các lượt đang chạy. Kết quả dở dang không được giữ làm ứng viên. Bạn có thể chạy lại run sau.")
        }
        // Without a maximum, every frame of the sidebar animation measures the whole window again.
        .frame(minWidth: 1024, maxWidth: .infinity, minHeight: 720, maxHeight: .infinity)
        .environment(\.chatColumnWidth, chatColumn)
        .onGeometryChange(for: CGFloat.self, of: { Metrics.chatColumn(window: $0.size.width) }) { chatColumn = $0 }
        .background(WindowBridge { window in
            hostWindow = window
            SidebarCollapseFix.apply(to: window)
        })
        // Narrow windows give the run the width; the sidebar button brings the list back.
        .onGeometryChange(for: Bool.self, of: Self.isCompact, action: setCompact)
        .sheet(isPresented: $showsPalette) { PaletteView(items: paletteItems) }
        .sheet(isPresented: $showsNewRun, onDismiss: { newRunSeed = nil }) {
            if let workspace {
                CoreNewRunSheet(workspace: workspace, seed: newRunSeed)
            } else {
                NewRunSheet(model: model, projectName: projectName, preset: preset)
            }
        }
        .focusedSceneValue(\.showPalette, WindowAction { showsPalette = true })
        .focusedSceneValue(\.newRun, WindowAction { showsNewRun = true })
        .focusedSceneValue(\.newChat, workspace?.supportsDiscovery == true ? WindowAction { selection = .newChat } : nil)
        .onChange(of: model.newRunRequested) { _, requested in
            guard requested else { return }
            model.newRunRequested = false
            newRunSeed = model.newRunSeed
            model.newRunSeed = nil
            showsNewRun = true
        }
        .sheet(item: $noteDraft) { item in
            if let memory = workspace?.memory { NoteEditor(memory: memory, editing: item) }
        }
        .environment(\.frozenAt, model.store.frozenAt)
        .environment(\.coreAcceptsCommands, model.canSendCommands)
        .onAppear {
            model.startListening()
            RunCallCenter.shared.openProject = { openWindow(id: ProjectWindow.id, value: $0) }
        }
        .onChange(of: model.run?.id, initial: true) { _, runID in runChanged(to: runID) }
        // P7: an interactive run opens on its Lead conversation; Tasks stays one click away.
        .onChange(of: model.conversation?.runID) { old, new in
            if let new, new != old { tab = .lead }
        }
        .onAppear { if model.conversation != nil { tab = .lead } }
        // The composer and Settings say which CLI needs attention, so the check runs by itself once.
        .task(id: workspace?.projectName) {
            guard let workspace, workspace.client.supportsCLICheck else { return }
            if workspace.cliStatus == nil { await workspace.checkCLIs(refresh: false) }
            if workspace.cliStatus?.hasChecked == false { await workspace.checkCLIs(refresh: true) }
        }
        .onChange(of: model.needsYou.first?.id) { _, taskID in
            if let taskID { selectedTaskID = taskID }
        }
        .alert("Lệnh chưa thực hiện", isPresented: $model.showsCommandError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.commandError ?? "")
        }
    }

    private var title: String {
        switch selection {
        case .newChat: "Cuộc trò chuyện mới"
        case .thread: workspace?.discovery?.snapshot?.title.map { RunTitle.cut($0, limit: 48) } ?? "Trò chuyện"
        case .team: "Đội & preset"
        case .extensions: "Skills, MCP & plugin"
        case .providers: "Nhà cung cấp"
        // The toolbar shares a narrow window with the view picker; the full goal is in the header.
        case .run, nil: model.run.map { RunTitle.short($0.goal, limit: isCompact ? 18 : 32) } ?? projectName
        }
    }

    /// The accept stage shows the diff, which wants the wider inspector.
    private var showsDiff: Bool { isRunSelected && tab == .tasks && model.run?.stage == .accept }

    private var subtitle: String {
        // The run mode is in the header line; the toolbar keeps only where you are.
        [projectName, sampleLabel].compactMap(\.self).joined(separator: " · ")
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isRunSelected {
            ToolbarItem(placement: .principal) {
                Picker("Chế độ xem", selection: $tab) {
                    ForEach(RunTab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        if isRunSelected, let thread = model.run.flatMap({ Int64($0.id) }).flatMap({ workspace?.thread(of: $0) }) {
            ToolbarItem(placement: .navigation) {
                Button("Về cuộc trò chuyện", systemImage: "bubble.left.and.bubble.right") { selection = .thread(thread) }
                    .help("Về cuộc trò chuyện đã giao việc này")
            }
        }
        if isRunSelected || (threadRun != nil && model.desktop?.facts.isActive == true), let desktop = model.desktop {
            ToolbarItemGroup(placement: .primaryAction) {
                RunControls(model: model, facts: desktop.facts, confirmCancel: { confirmsCancel = true })
            }
        }
        if let threadRun {
            ToolbarItem(placement: .primaryAction) {
                Button("Chi tiết run", systemImage: "list.bullet.rectangle") { showRunPage(.tasks) }
                    .help("Mở trang run #\(threadRun) với tác vụ và nhật ký")
            }
        }
        if selection != .providers {
            ToolbarItem(placement: .primaryAction) {
                Button("Bảng chi tiết", systemImage: "sidebar.trailing") {
                    showsInspector.toggle()
                    // Closing the pane in a conversation puts away the agent it showed.
                    if !showsInspector, isChatting { selectedAgent = nil }
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help("Hiện hoặc ẩn bảng chi tiết (⌥⌘I)")
            }
        }
    }

    private var paletteItems: [PaletteItem] {
        var items: [PaletteItem] = []
        if model.run?.stage == .plan {
            items.append(PaletteItem(group: .commands, title: "Duyệt và giao việc", shortcut: "⌘↩") {
                Task { await model.approvePlan() }
            })
        }
        for task in model.needsYou {
            items.append(PaletteItem(group: .commands, title: "Xử lý \(task.id): \(task.title)") {
                selection = model.run.map { .run($0.id) }
                tab = .tasks
                selectedTaskID = task.id
                showsInspector = true
            })
        }
        items.append(PaletteItem(group: .commands, title: "Run mới…", shortcut: "⇧⌘N") { showsNewRun = true })
        if workspace?.supportsDiscovery == true {
            items.append(PaletteItem(group: .commands, title: "Cuộc trò chuyện mới", shortcut: "⌘N") { selection = .newChat })
        }
        for runTab in RunTab.allCases {
            items.append(PaletteItem(group: .goTo, title: runTab.title) {
                selection = model.run.map { .run($0.id) }
                tab = runTab
            })
        }
        if let workspace {
            for page in SettingsPage.pages(workspace.client) {
                items.append(PaletteItem(group: .settings, title: page.title) { openSettings(page) })
            }
        } else {
            items.append(PaletteItem(group: .goTo, title: "Đội & preset") { selection = .team })
            items.append(PaletteItem(group: .goTo, title: "Skills, MCP & plugin") { selection = .extensions })
            items.append(PaletteItem(group: .settings, title: "Nhà cung cấp") { selection = .providers })
        }
        items.append(PaletteItem(group: .settings, title: showsInspector ? "Ẩn bảng chi tiết" : "Hiện bảng chi tiết", shortcut: "⌥⌘I") {
            showsInspector.toggle()
        })
        return items
    }

    private var sidebarButton: some View {
        let isHidden = columns == .detailOnly
        return Button(isHidden ? "Hiện thanh bên" : "Ẩn thanh bên", systemImage: "sidebar.leading") {
            withAnimation { columns = isHidden ? .all : .detailOnly }
        }
        .help(isHidden ? "Hiện thanh bên" : "Ẩn thanh bên")
    }

    /// The run shown inside the open conversation.
    private var threadRun: Int64? {
        guard case .thread = selection, let snapshot = workspace?.discovery?.snapshot, let id = model.run.flatMap({ Int64($0.id) }),
              RunPlace.shows(run: id, parent: model.desktop?.facts.parent, in: snapshot) else { return nil }
        return id
    }

    /// A run handed over from a conversation shows there, and the project reopens there.
    private func runChanged(to runID: String?) {
        selectedAgent = nil
        guard let runID, selection == nil || model.store.desktop != nil else { return }
        if let id = Int64(runID), let workspace {
            selection = RunPlace.selection(run: id, parent: model.desktop?.facts.parent, from: selection,
                                           open: workspace.discovery?.snapshot, thread: workspace.thread(of: id))
        } else {
            selection = .run(runID)
        }
        selectedTaskID = model.needsYou.first?.id
        selectedLogID = nil
    }

    /// The run in front of the person. Nil while another window or app is active.
    private var runInView: Int64? {
        guard appearsActive else { return nil }
        return threadRun ?? (isRunSelected ? model.run.flatMap { Int64($0.id) } : nil)
    }

    /// Brings a run called from a notification forward, in its conversation when that is known.
    private func show(_ run: Int64?) {
        guard let run, let workspace else { return }
        workspace.runToShow = nil
        hostWindow?.makeKeyAndOrderFront(nil)
        selection = workspace.thread(of: run).map(SidebarItem.thread) ?? .run(String(run))
    }

    private func showRunPage(_ page: RunTab) {
        selection = model.run.map { .run($0.id) }
        tab = page
    }

    private func openAgent(_ id: String) {
        selectedAgent = id
        leadPane = .subagents
        showsInspector = true
    }

    private var isRunSelected: Bool {
        if case .run = selection { true } else { false }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .newChat, .thread:
            if let workspace, let discovery = workspace.discovery {
                DiscoveryView(workspace: workspace, session: discovery, canSendCommands: model.canSendCommands && !workspace.coreIsDown,
                              openRun: { id in selection = .run(String(id)); tab = .tasks },
                              openTeam: { lead, preset in openSettings(.team, team: preset, lead: lead) },
                              openSettings: { openSettings($0) }, links: cardLinks, openAgent: openAgent)
            }
        case .run:
            Group {
                switch tab {
                case .tasks: runContent
                case .activity: ActivityView(model: model, search: searchText, selection: $selectedLogID)
                case .lead:
                    LeadView(model: model, workspace: workspace, openRun: { id in
                        Task { await workspace?.open(run: id) }
                    }, showTasks: { tab = .tasks }, links: cardLinks, openAgent: openAgent)
                }
            }
            // Search belongs to a run; settings pages have nothing to search.
            .searchable(text: $searchText, placement: .toolbar, prompt: "Tìm trong run")
        case .team:
            if let config {
                TeamView(config: config, selection: $selectedMember)
            } else {
                ContentUnavailableView("Chưa có preset", systemImage: "person.3")
            }
        case .extensions:
            if let config {
                ExtensionsView(config: config, model: model, tab: $extensionsTab, selection: $selectedExtension)
            } else {
                ContentUnavailableView("Chưa có preset", systemImage: "puzzlepiece.extension")
            }
        case .providers:
            if let config {
                ProvidersView(config: config)
            } else {
                ContentUnavailableView("Chưa có nhà cung cấp", systemImage: "server.rack")
            }
        case nil:
            let empty = Self.emptyRunState(hasRuns: hasRuns)
            ContentUnavailableView {
                Label(empty.title, systemImage: "square.stack.3d.up")
            } description: {
                Text(empty.detail)
            } actions: {
                Button("Run mới…") { showsNewRun = true }
                    .disabled(!model.canSendCommands)
            }
        }
    }

    @ViewBuilder
    private var runContent: some View {
        switch model.run?.stage {
        case .plan: PlanView(model: model)
        case .accept: AcceptView(model: model)
        case .ship: ShipView(model: model)
        default: RunTasksView(model: model, selection: $selectedTaskID, layout: $taskLayout) { tab = .activity }
        }
    }

    @ViewBuilder
    private var inspector: some View {
        switch (selection, tab) {
        case (.newChat, _), (.thread, _):
            if threadRun != nil, selectedAgent != nil {
                SubagentsPane(model: model, mode: $leadPane, selection: $selectedAgent, links: cardLinks)
            } else if let workspace, let discovery = workspace.discovery {
                DiscoveryInspector(workspace: workspace, session: discovery,
                                   openRun: { id in selection = .run(String(id)); tab = .tasks })
            }
        case (.team, _): teamInspector
        case (.extensions, _): extensionInspector
        case (.providers, _):
            ContentUnavailableView("Nhà cung cấp", systemImage: "server.rack", description: Text("Mỗi CLI tự giữ thông tin đăng nhập."))
        case (.run, .activity): activityInspector
        case (.run, .lead): SubagentsPane(model: model, mode: $leadPane, selection: $selectedAgent, links: cardLinks)
        default: taskInspector
        }
    }

    /// Where a subagent card leads, from the thread or the Subagents pane.
    private var cardLinks: CardLinks {
        CardLinks(
            openTask: { id in selectedTaskID = id; taskLayout = .list; showRunPage(.tasks) },
            openGraph: { id in selectedTaskID = id; taskLayout = .graph; showRunPage(.tasks) },
            openActivity: { showRunPage(.activity) },
            newRun: { showsNewRun = true },
            saveNote: workspace?.memory == nil ? nil : { text in
                noteDraft = NoteEditing(note: nil, body: text, origin: model.run.flatMap { Int64($0.id) })
            })
    }

    private func openAccess() {
        selection = .extensions
        extensionsTab = .access
        selectedExtension = nil
    }

    @ViewBuilder
    private var teamInspector: some View {
        if let config, let selectedMember {
            TeamMemberInspector(config: config, role: selectedMember, editPermissions: openAccess)
        } else {
            ContentUnavailableView("Chọn một agent", systemImage: "person.3", description: Text("Runtime, model và quyền của agent hiện ở đây."))
        }
    }

    @ViewBuilder
    private var extensionInspector: some View {
        if let config, let selectedExtension, extensionsTab != .access, selectedExtension.tab == extensionsTab {
            ExtensionInspector(config: config, item: selectedExtension, openAccess: openAccess)
        } else {
            ContentUnavailableView(extensionsTab == .access ? "Quyền theo role" : "Chọn một mục",
                                   systemImage: "puzzlepiece.extension",
                                   description: Text(extensionsTab == .access ? "Đổi một ô, rồi Áp dụng (⌘S). Lượt đang chạy không bị đổi." : "Các role đang dùng mục này hiện ở đây."))
        }
    }

    @ViewBuilder
    private var activityInspector: some View {
        if let entry = model.store.log.first(where: { $0.seq == selectedLogID }) {
            let taskID: String? = if case .role(let name) = entry.actor { model.tasks.first { $0.role == name }?.id } else { nil }
            EventInspector(entry: entry, openTask: { id in
                selectedTaskID = id
                tab = .tasks
            }, taskID: taskID)
        } else {
            ContentUnavailableView("Chọn một sự kiện", systemImage: "list.bullet.rectangle", description: Text("Nội dung thô của sự kiện hiện ở đây."))
        }
    }

    @ViewBuilder
    private var taskInspector: some View {
        let task = selectedTaskID.flatMap { model.store.tasks[$0] }
        let desktop = model.desktop
        switch (model.run?.stage, task) {
        case (_, _) where desktop?.facts.canRetry == true && task == nil:
            RunRetryInspector(model: model, workspace: workspace)
        case (_, _) where desktop?.gate?.isSteering == true:
            SteeringInspector(model: model, gate: desktop!.gate!)
        case (.plan, _):
            PlanInspector(model: model)
        case (.accept, _) where desktop != nil:
            CandidateInspector(model: model)
        case (.accept, _):
            DiffInspector(model: model)
        case (.ship, _):
            ShipInspector(model: model)
        case (_, let task?) where desktop?.gate?.kind == "correction" && !(desktop?.correctableFindings(for: task.id).isEmpty ?? true):
            CoreCorrectionInspector(model: model, task: task)
        case (_, let task?) where task.state == .reviewFailed:
            if let review = model.store.reviews[task.id] {
                CorrectionInspector(model: model, task: task, review: review)
            } else {
                TaskDetailInspector(model: model, task: task) { tab = .activity }
            }
        case (_, let task?) where desktop?.gate?.kind == "recovery" && desktop?.gate?.taskId == task.id:
            CoreRecoveryInspector(model: model, task: task, gate: desktop!.gate!)
        case (_, let task?) where desktop?.facts.canRetry == true:
            RunRetryInspector(model: model, workspace: workspace, task: task)
        case (_, let task?) where task.state.needsYou:
            RetryInspector(model: model, task: task)
        case (_, let task?):
            TaskDetailInspector(model: model, task: task) { tab = .activity }
        case (_, nil) where desktop?.quota != nil || desktop?.tools != nil || desktop?.contextBudget != nil
                            || (desktop?.canReadExecutionReport == true && desktop?.facts.mode != .rehearse):
            RunQuotaInspector(model: model)
        case (_, nil) where model.run == nil:
            ContentUnavailableView(hasRuns ? "Chưa chọn run" : "Chưa có run", systemImage: "sidebar.trailing",
                                   description: Text("Kế hoạch, lệnh và bằng chứng của run hiện ở đây."))
        default:
            ContentUnavailableView("Chọn một tác vụ", systemImage: "sidebar.trailing", description: Text("Chi tiết, phạm vi và lệnh hiện ở đây."))
        }
    }

    /// Whether the open project already has runs, so an empty window asks for a choice instead of a first run.
    private var hasRuns: Bool { workspace?.history.isEmpty == false }

    /// Wording for the main pane when no run is selected.
    nonisolated static func emptyRunState(hasRuns: Bool) -> (title: String, detail: String) {
        hasRuns ? ("Chưa chọn run", "Chọn một run ở thanh bên hoặc tạo run mới.")
            : ("Chưa có run", "Tạo run mới để giao việc cho đội.")
    }

    /// The sidebar icon for a run: a person when it needs you, otherwise what the squad is doing.
    nonisolated static func runSymbol(for tasks: [SquadTask]) -> String {
        if tasks.contains(where: \.state.needsYou) { return "person.fill" }
        if tasks.contains(where: \.state.isRunning) { return "circle.dotted" }
        return "clock"
    }
}

/// Captures the hosting `NSWindow` for AppKit split-view coordination without affecting layout.
private struct WindowBridge: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> Void

    final class ProbeView: NSView {
        var onWindow: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let callback = onWindow
            Task { @MainActor in callback?(window) }
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onWindow = onWindow
        if let window = nsView.window {
            let callback = onWindow
            Task { @MainActor in callback(window) }
        }
    }
}

/// Prevents AppKit `NSSplitViewController` from expanding the enclosing `NSWindow` by the
/// sidebar width (+240 pt) when `NavigationSplitView` reveals the sidebar across `compactWindowWidth`.
@MainActor
private enum SidebarCollapseFix {
    static func apply(to window: NSWindow) {
        for controller in splitViewControllers(in: window) {
            for item in controller.splitViewItems where item.behavior == .sidebar {
                if item.collapseBehavior != .preferResizingSiblingsWithFixedSplitView {
                    item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
                }
            }
        }
    }

    static func preserveContentSize(of window: NSWindow, size: NSSize) {
        let restore: @MainActor () -> Void = { [weak window] in
            guard let window, !window.inLiveResize else { return }
            apply(to: window)
            let current = window.contentRect(forFrameRect: window.frame).size
            if abs(current.width - size.width) > 0.5 || abs(current.height - size.height) > 0.5 {
                window.setContentSize(size)
            }
        }
        DispatchQueue.main.async(execute: restore)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: restore)
    }

    private static func splitViewControllers(in window: NSWindow) -> [NSSplitViewController] {
        var found: [NSSplitViewController] = []
        var seen = Set<ObjectIdentifier>()

        func record(_ controller: NSViewController) {
            let id = ObjectIdentifier(controller)
            guard seen.insert(id).inserted else { return }
            if let split = controller as? NSSplitViewController {
                found.append(split)
            }
            for child in controller.children {
                record(child)
            }
        }

        if let root = window.contentViewController {
            record(root)
        }
        if let contentView = window.contentView {
            func walkViews(_ view: NSView) {
                if let controller = view.nextResponder as? NSViewController {
                    record(controller)
                }
                for subview in view.subviews {
                    walkViews(subview)
                }
            }
            walkViews(contentView)
        }
        return found
    }
}
