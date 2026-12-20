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
    @State private var selectedTeam: String?
    /// Set when the discovery team step opens Đội & preset; seeds a new preset's Lead.
    @State private var teamLead: CoreIPC.LeadRequirement?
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
    }

    private nonisolated static func isCompact(_ proxy: GeometryProxy) -> Bool {
        proxy.size.width < Metrics.compactWindowWidth
    }

    private func setCompact(_ compact: Bool) {
        let wasCompact = isCompact
        isCompact = compact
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
            SidebarView(model: model, projectName: workspace?.projectName ?? projectName, workspace: workspace, selection: $selection)
                .navigationSplitViewColumnWidth(min: 200, ideal: Metrics.sidebarWidth, max: 300)
        } detail: {
            detail
                .inspector(isPresented: $showsInspector) {
                    inspector
                        .inspectorColumnWidth(min: 300, ideal: showsDiff ? Metrics.diffInspectorWidth : Metrics.inspectorWidth, max: 440)
                }
        }
        .navigationTitle(title)
        .navigationSubtitle(isRunSelected ? subtitle : selection == nil ? (workspace == nil ? sampleLabel ?? "" : "Rust Core") : workspace?.projectName ?? projectName)
        .toolbar { toolbar }
        // CLI and MCP settings use the full content column.
        .onChange(of: selection) { _, newSelection in
            showsInspector = newSelection != .providers && newSelection != .tools
            // Picking a history row shows that run; Core restores its gate and dispatches nothing.
            if case .run(let id) = newSelection, id != model.run?.id, let workspace, let runID = Int64(id) {
                Task { await workspace.open(run: runID) }
            }
        }
        // A run that ends while the question is open has nothing left to cancel.
        .onChange(of: model.desktop?.facts.isActive) { _, active in
            if active != true { confirmsCancel = false }
        }
        .confirmationDialog("Hủy run này?", isPresented: $confirmsCancel) {
            Button("Hủy run", role: .destructive) { Task { await model.controlRun(.cancel) } }
        } message: {
            Text("Core dừng các lượt đang chạy. Kết quả dở dang không được giữ làm ứng viên. Bạn có thể chạy lại run sau.")
        }
        .frame(minWidth: 1024, minHeight: 720)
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
        .onAppear { model.startListening() }
        .onChange(of: model.run?.id, initial: true) { _, runID in
            selectedAgent = nil
            if let runID, selection == nil || model.store.desktop != nil {
                selection = .run(runID)
                selectedTaskID = model.needsYou.first?.id
                selectedLogID = nil
            }
        }
        // P7: an interactive run opens on its Lead conversation; Tasks stays one click away.
        .onChange(of: model.conversation?.runID) { old, new in
            if let new, new != old { tab = .lead }
        }
        .onAppear { if model.conversation != nil { tab = .lead } }
        // Until the first CLI check is saved, the window opens on it.
        .task(id: workspace?.projectName) {
            guard let workspace, workspace.client.supportsCLICheck else { return }
            if workspace.cliStatus == nil { await workspace.checkCLIs(refresh: false) }
            if CLICheckText.opensFirst(workspace.cliStatus), model.run == nil { selection = .providers }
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
        case .discovery: "Trao đổi với Lead"
        case .team: "Đội & preset"
        case .extensions: "Skills, MCP & plugin"
        case .memory: "Ghi chú dự án"
        case .tools: "Công cụ MCP"
        case .providers: workspace?.client.supportsCLICheck == true ? "Kiểm tra CLI" : "Nhà cung cấp"
        // The toolbar shares a narrow window with the view picker; the full goal is in the header.
        case .run, nil: model.run.map { RunTitle.short($0.goal, limit: isCompact ? 18 : 32) } ?? projectName
        }
    }

    /// The accept stage shows the diff, which wants the wider inspector.
    private var showsDiff: Bool { isRunSelected && tab == .tasks && model.run?.stage == .accept }

    private var subtitle: String {
        // The run mode is in the header line; the toolbar keeps only where you are.
        let source = workspace == nil ? sampleLabel : "Rust Core"
        return [workspace?.projectName ?? projectName, source].compactMap(\.self).joined(separator: " · ")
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
        if isRunSelected, let desktop = model.desktop {
            ToolbarItemGroup(placement: .primaryAction) {
                RunControls(model: model, facts: desktop.facts, confirmCancel: { confirmsCancel = true })
            }
        }
        if selection != .providers && selection != .tools {
            ToolbarItem(placement: .primaryAction) {
                Button("Bảng chi tiết", systemImage: "sidebar.trailing") {
                showsInspector.toggle()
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
            items.append(PaletteItem(group: .goTo, title: "Trao đổi với Lead") { selection = .discovery })
        }
        for runTab in RunTab.allCases {
            items.append(PaletteItem(group: .goTo, title: runTab.title) {
                selection = model.run.map { .run($0.id) }
                tab = runTab
            })
        }
        items.append(PaletteItem(group: .goTo, title: "Đội & preset") { selection = .team })
        items.append(PaletteItem(group: .goTo, title: "Skills, MCP & plugin") { selection = .extensions })
        if workspace?.memory != nil { items.append(PaletteItem(group: .goTo, title: "Ghi chú dự án") { selection = .memory }) }
        if workspace?.client.supportsMCPGateway == true {
            items.append(PaletteItem(group: .settings, title: "Công cụ MCP") { selection = .tools })
        }
        items.append(PaletteItem(group: .settings, title: workspace?.client.supportsCLICheck == true ? "Kiểm tra CLI" : "Nhà cung cấp") { selection = .providers })
        items.append(PaletteItem(group: .settings, title: showsInspector ? "Ẩn bảng chi tiết" : "Hiện bảng chi tiết", shortcut: "⌥⌘I") {
            showsInspector.toggle()
        })
        return items
    }

    private var isRunSelected: Bool {
        if case .run = selection { true } else { false }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .discovery:
            if let workspace, let discovery = workspace.discovery {
                DiscoveryView(workspace: workspace, session: discovery, canSendCommands: model.canSendCommands,
                              newRun: { showsNewRun = true },
                              openRun: { id in selection = .run(String(id)); tab = .tasks },
                              openTeam: { lead, preset in teamLead = lead; selectedTeam = preset; selection = .team })
            } else {
                ContentUnavailableView("Chưa hỗ trợ", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Core đang kết nối chưa hỗ trợ trao đổi trước khi tạo run. Bạn vẫn có thể tạo Run mới trực tiếp."))
            }
        case .run:
            Group {
                switch tab {
                case .tasks: runContent
                case .activity: ActivityView(model: model, search: searchText, selection: $selectedLogID)
                case .lead:
                    LeadView(model: model, openRun: { id in
                        Task { await workspace?.open(run: id) }
                    }, showTasks: { tab = .tasks }, links: cardLinks, openAgent: { id in
                        selectedAgent = id
                        leadPane = .subagents
                        showsInspector = true
                    })
                }
            }
            // Search belongs to a run; settings pages have nothing to search.
            .searchable(text: $searchText, placement: .toolbar, prompt: "Tìm trong run")
        case .team:
            if let workspace {
                CoreTeamView(workspace: workspace, selection: $selectedTeam, lead: teamLead)
            } else if let config {
                TeamView(config: config, selection: $selectedMember)
            } else {
                ContentUnavailableView("Chưa có preset", systemImage: "person.3")
            }
        case .extensions:
            if let workspace, workspace.client.health.supports("v1.extensions") {
                CoreExtensionsView(workspace: workspace)
            } else if workspace != nil {
                ContentUnavailableView("Chưa hỗ trợ", systemImage: "puzzlepiece.extension",
                                       description: Text("Core này chưa có kho skill, MCP và plugin. Khởi động lại Core bản mới khi không có run nào chạy."))
            } else if let config {
                ExtensionsView(config: config, model: model, tab: $extensionsTab, selection: $selectedExtension)
            } else {
                ContentUnavailableView("Chưa có preset", systemImage: "puzzlepiece.extension")
            }
        case .memory:
            if let workspace, let memory = workspace.memory {
                ProjectNotesView(workspace: workspace, memory: memory)
            } else {
                ContentUnavailableView("Chưa hỗ trợ", systemImage: "note.text",
                                       description: Text("Core này chưa có ghi chú dự án. Khởi động lại Core bản mới khi không có run nào chạy."))
            }
        case .tools:
            if let workspace, workspace.client.supportsMCPGateway {
                MCPSettingsView(client: workspace.client, project: workspace.canonicalProject)
                    .id(workspace.canonicalProject)
            } else {
                ContentUnavailableView("Core chưa hỗ trợ công cụ MCP", systemImage: "wrench.and.screwdriver")
            }
        case .providers:
            if let workspace, workspace.client.supportsCLICheck {
                CLICheckView(workspace: workspace)
            } else if let workspace {
                CoreProvidersView(workspace: workspace)
            } else if let config {
                ProvidersView(config: config)
            } else {
                ContentUnavailableView("Chưa có nhà cung cấp", systemImage: "server.rack")
            }
        case nil:
            let empty = Self.emptyRunState(hasRuns: hasRuns, discovery: workspace?.supportsDiscovery == true)
            ContentUnavailableView {
                Label(empty.title, systemImage: "square.stack.3d.up")
            } description: {
                Text(empty.detail)
            } actions: {
                if workspace?.supportsDiscovery == true {
                    Button("Trao đổi với Lead") { selection = .discovery }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canSendCommands)
                }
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
        case (.discovery, _):
            if let workspace, let discovery = workspace.discovery {
                DiscoveryInspector(workspace: workspace, session: discovery,
                                   openRun: { id in selection = .run(String(id)); tab = .tasks })
            } else {
                ContentUnavailableView("Trao đổi với Lead", systemImage: "bubble.left.and.bubble.right",
                                       description: Text("Core đang kết nối chưa hỗ trợ trao đổi trước khi tạo run."))
            }
        case (.team, _): teamInspector
        case (.extensions, _): extensionInspector
        case (.memory, _):
            ContentUnavailableView("Ghi chú dự án", systemImage: "note.text",
                                   description: Text("Chỉ Lead đọc ghi chú, và chỉ những phiên bản bạn chọn khi tạo run."))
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
            openTask: { id in selectedTaskID = id; taskLayout = .list; tab = .tasks },
            openGraph: { id in selectedTaskID = id; taskLayout = .graph; tab = .tasks },
            openActivity: { tab = .activity },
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
        if workspace != nil {
            ContentUnavailableView("Preset cho run mới", systemImage: "person.3",
                                   description: Text("Lưu preset chỉ ảnh hưởng run tạo sau đó. Run đang chạy giữ ảnh chụp đội của nó."))
        } else if let config, let selectedMember {
            TeamMemberInspector(config: config, role: selectedMember, editPermissions: openAccess)
        } else {
            ContentUnavailableView("Chọn một agent", systemImage: "person.3", description: Text("Runtime, model và quyền của agent hiện ở đây."))
        }
    }

    @ViewBuilder
    private var extensionInspector: some View {
        if workspace != nil {
            ContentUnavailableView("Skill cho run mới", systemImage: "puzzlepiece.extension",
                                   description: Text("Ghim lưu vào preset và chỉ áp dụng cho run tạo sau đó. Run cũ giữ danh sách skill đã nạp."))
        } else if let config, let selectedExtension, extensionsTab != .access, selectedExtension.tab == extensionsTab {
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
    nonisolated static func emptyRunState(hasRuns: Bool, discovery: Bool) -> (title: String, detail: String) {
        if hasRuns {
            return ("Chưa chọn run", discovery
                    ? "Chọn một run ở thanh bên, trao đổi với CLI Lead hoặc tạo run mới."
                    : "Chọn một run ở thanh bên hoặc tạo run mới.")
        }
        return ("Chưa có run", discovery
                ? "Trao đổi mục tiêu với một CLI Lead hoặc tạo run mới trực tiếp."
                : "Tạo run mới để giao việc cho đội.")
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
