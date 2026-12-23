import Foundation
import Observation
import OmniCore

/// A real Rust Core connection: the open project, its saved teams, run history and CLI probe.
/// Previews never create one, so sample data and real sessions stay apart.
@Observable
@MainActor
public final class WorkspaceModel {
    public let model: AppModel
    @ObservationIgnored let session: RustSession
    public private(set) var project: URL
    public private(set) var history: [CoreIPC.Summary] = []
    public private(set) var historyComplete = false
    /// Other projects of this service, newest first (P1). Empty from an older Core.
    public private(set) var projects: [CoreIPC.ProjectRow] = []
    public private(set) var projectsComplete = true
    /// Core's per-run observations (P1), or nil when only the version probe exists.
    public private(set) var reports: [Runtime: CoreIPC.ProviderReport]?
    public private(set) var reportsRun: Int64?
    public private(set) var teams: [String] = []
    public private(set) var providers: [CoreIPC.Provider]?
    /// The last explicit version check for worker pins. Only `checkWorkerVersions` sets it.
    public private(set) var workerPinCheck: WorkerPinCheck?
    public private(set) var checkingWorkerPins = false
    /// The last `v1.cli_status` answer: install and sign-in state of each CLI.
    public private(set) var cliStatus: CoreIPC.CLIStatusReport?
    public private(set) var checkingCLIs = false
    /// Model catalogs, asked for lazily when a picker or the check page first needs one.
    public private(set) var catalogs: [Runtime: CoreIPC.ModelCatalog] = [:]
    public private(set) var catalogLoading: Set<Runtime> = []
    /// CLIs used by the preset last opened, for the sidebar warning.
    public private(set) var presetRuntimes: Set<Runtime> = []
    /// The last read that failed, in words for the person. Reads never start work.
    public private(set) var readError: String?
    /// The last periodic read found no Core. A conversation has no run whose connection could say so.
    public private(set) var coreIsDown = false
    /// The run being attached, so a conversation does not ask for it twice.
    @ObservationIgnored private var opening: Int64?
    /// A run the person asked for from a notification. The window shows it, then clears this.
    var runToShow: Int64?
    /// The run this window shows while it is the active one.
    @ObservationIgnored private var runInView: Int64?
    @ObservationIgnored private let watch = RunWatch()
    /// Shared by every window. Tests use their own.
    @ObservationIgnored var callCenter = RunCallCenter.shared
    /// Runs of this window that wait for the person or ended.
    private var calls: [RunCall] = []
    @ObservationIgnored private var historyLoading = false
    @ObservationIgnored private var memoryCache: ProjectMemory?
    @ObservationIgnored private var discoveryCache: DiscoverySession?

    init(session: RustSession, model: AppModel, project: URL) {
        self.session = session
        self.model = model
        self.project = project
    }

    public var projectName: String { project.lastPathComponent }

    /// P14: notes of the open project only. Switching projects starts a fresh list.
    public var memory: ProjectMemory? {
        guard client.supportsMemory else { return nil }
        let current = canonicalProject
        if memoryCache?.project != current { memoryCache = ProjectMemory(client: client, project: current) }
        return memoryCache
    }

    /// Lead P2: whether the connected Core advertises all five pre-run discovery methods.
    public var supportsDiscovery: Bool { client.supportsDiscovery }

    /// Lead P3: whether the connected Core supports design review and team assembly.
    public var supportsDesignReview: Bool { client.supportsDesignReview }
    public var supportsTeamAssembly: Bool { client.supportsTeamAssembly }

    /// Lead P3: starts one linked interactive coordinate run via `v1.design_start_plan` (never `v1.start`),
    /// attaches the returned run ID to the run session, refreshes history, and retains the discovery thread selection.
    @discardableResult
    public func startDiscoveryPlan(assemblyDigest: String, key: String? = nil) async -> Int64? {
        guard let discovery else { return nil }
        guard let runID = await discovery.startPlan(assemblyDigest: assemblyDigest, key: key) else { return nil }
        await attachDiscoveryRun(runID)
        return runID
    }

    /// The project's unfinished run, if any. Core starts no second one beside it.
    var activeRun: Int64? { history.first { $0.project == canonicalProject && RunFacts.active($0.status) }?.id }

    /// The profile a new run of this project starts with: the saved choice, or balanced for a project without runs.
    var startingAutonomy: CoreIPC.Autonomy? {
        let isNew = historyComplete && !history.contains { $0.project == canonicalProject }
            && RunDefaults.load(project: canonicalProject) == nil
        return AutonomyDefault.start(project: canonicalProject, isNew: isNew, offered: client.workerSupport.autonomy)
    }

    /// Keeps the profile of an accepted run, so a project that began balanced stays so on its second run.
    private func remember(autonomy: CoreIPC.Autonomy?) {
        guard !client.workerSupport.autonomy.isEmpty else { return }
        AutonomyDefault.save(autonomy, project: canonicalProject)
    }

    /// Hands the card's work to its team and opens the new run at its plan. Nil when a step was refused.
    @discardableResult
    func handOver(_ order: CoreIPC.HandoverOrder, again: Bool = false) async -> Int64? {
        guard let discovery, let lead = discovery.snapshot?.leadRequirement else { return nil }
        guard let runID = await discovery.handOver(order, again: again) else { return nil }
        RunDefaults(preset: order.preset, mode: .coordinate, test: order.test).save(project: canonicalProject)
        ChatDefaults(lead: lead, team: order.preset).save(project: canonicalProject)
        remember(autonomy: order.executionPolicy?.autonomy)
        await attachDiscoveryRun(runID)
        return runID
    }

    /// Lead P3: explicit receipt recovery for an uncertain `v1.design_start_plan`.
    @discardableResult
    public func retryDiscoveryStartPlan() async -> Int64? {
        guard let discovery else { return nil }
        guard let runID = await discovery.retryStartPlan() else { return nil }
        await attachDiscoveryRun(runID)
        return runID
    }

    private func attachDiscoveryRun(_ runID: Int64) async {
        await open(run: runID)
        await loadHistory(reset: true)
        await loadProjects(reset: true)
    }

    /// Lead P2: project-bound pre-run Lead conversation beside the active run session.
    public var discovery: DiscoverySession? {
        guard client.supportsDiscovery else { return nil }
        let current = canonicalProject
        if let existing = discoveryCache {
            if existing.project != current { existing.setProject(current) }
            return existing
        }
        let created = DiscoverySession(client: client, project: current)
        discoveryCache = created
        return created
    }

    /// Reconnects discovery to a fresh Core client while keeping the open thread, drafts and receipt state.
    @discardableResult
    public func reconnectDiscovery(home: URL? = nil) async -> Bool {
        do {
            let fresh = try await RustCoreClient.connect(home: home)
            if let existing = discoveryCache {
                await existing.reconnect(client: fresh)
            } else if fresh.supportsDiscovery {
                let created = DiscoverySession(client: fresh, project: canonicalProject)
                discoveryCache = created
                await created.loadThreads(reset: true)
            }
            readError = nil
            return true
        } catch {
            readError = AppModel.message(for: error)
            return false
        }
    }

    /// Canonical path, as Core stores it on every run.
    public var canonicalProject: String {
        guard let resolved = realpath(project.path, nil) else { return project.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// History grouped by canonical project, the open project first. With `v1.projects`
    /// the history holds only the open project; other projects are listed separately.
    public var groups: [(project: String, runs: [CoreIPC.Summary])] {
        let current = canonicalProject
        let grouped = Dictionary(grouping: history, by: \.project)
        return grouped.keys.sorted { lhs, rhs in
            lhs == current ? true : rhs == current ? false : lhs < rhs
        }.map { ($0, grouped[$0]!.sorted { $0.id > $1.id }) }
    }

    public var client: RustCoreClient { session.client }

    var filtersByProject: Bool { client.health.supports("v1.projects") }

    /// Projects other than the open one.
    public var otherProjects: [CoreIPC.ProjectRow] {
        let current = canonicalProject
        return projects.filter { $0.project != current }
    }

    public func reload() async {
        await loadHistory(reset: true)
        await loadProjects(reset: true)
        do { teams = try await client.teams() } catch { readError = AppModel.message(for: error) }
        await discovery?.loadThreads(reset: true)
    }

    /// Up to 50 rows per page, newest first. The cursor is exclusive.
    public func loadHistory(reset: Bool = false) async {
        guard !historyLoading, reset || !historyComplete else { return }
        historyLoading = true
        defer { historyLoading = false }
        do {
            let page = try await client.history(project: filtersByProject ? canonicalProject : nil,
                                                before: reset ? nil : history.last?.id)
            let merged = (reset ? [] : history) + page
            history = Array(Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new }).values).sorted { $0.id > $1.id }
            historyComplete = page.count < 50
            readError = nil
        } catch {
            readError = AppModel.message(for: error)
        }
    }

    /// Reads the newest page again and keeps older pages already loaded. Another window or the
    /// CLI can start runs, and rows other than the shown run change status, so the sidebar
    /// re-reads Core instead of trusting what it read when the window opened. A failed read
    /// keeps the rows: the connection footer reports the outage until a later read succeeds.
    public func refreshHistory() async {
        guard !historyLoading else { return }
        historyLoading = true
        defer { historyLoading = false }
        let page: [CoreIPC.Summary]
        do {
            page = try await client.history(project: filtersByProject ? canonicalProject : nil)
        } catch {
            if CoreLink.isAbsent(error) { coreIsDown = true }
            return
        }
        if coreIsDown {
            coreIsDown = false
            readError = nil
            await discoveryCache?.reconnect(client: client)
        }
        let older = page.count < 50 ? [] : history.filter { row in page.last.map { row.id < $0.id } ?? false }
        let merged = page + older
        if merged != history { history = merged }
    }

    var hasOpenRuns: Bool { watch.isWorking }

    func waits(run: Int64) -> Bool { calls.contains { $0.run == run && $0.kind.isDecision } }

    /// Reads what waits for the person in this project, whichever run the window shows.
    func readCalls() async {
        let read = await watch.read(history, project: canonicalProject, client: client)
        guard !Task.isCancelled else { return }
        if calls != read { calls = read }
        callCenter.update(self, calls: calls, inView: runInView, isWorking: hasOpenRuns)
    }

    /// Looking at a run is enough to stop announcing it.
    func look(at run: Int64?) {
        guard run != runInView else { return }
        runInView = run
        callCenter.update(self, calls: calls, inView: run, isWorking: hasOpenRuns)
    }

    /// Re-reads the newest history page while the window is open.
    func watchHistory(every interval: Duration = .seconds(3)) async {
        await readCalls()
        callCenter.releaseFollower(of: self)
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            await refreshHistory()
            await readCalls()
        }
    }

    /// Pages of 50 with an exclusive cursor on the last row's latest run.
    public func loadProjects(reset: Bool = false) async {
        guard filtersByProject, reset || !projectsComplete else { return }
        do {
            let page = try await client.projects(before: reset ? nil : projects.last?.lastId)
            projects = (reset ? [] : projects) + page.filter { row in reset || !projects.contains { $0.project == row.project } }
            projectsComplete = page.count < 50
        } catch {
            readError = AppModel.message(for: error)
        }
    }

    /// The pin check, unless it came from another connection.
    public var currentWorkerPins: WorkerPinCheck? {
        workerPinCheck.flatMap { $0.isCurrent(for: client.health) ? $0 : nil }
    }

    /// Runs `v1.probe` once because the person asked. Rendering, reconnecting, the registry and routing
    /// never call this, so pins only come from a check the person started.
    public func checkWorkerVersions() async {
        let support = client.workerSupport
        guard support.workerTools, !checkingWorkerPins else { return }
        checkingWorkerPins = true
        defer { checkingWorkerPins = false }
        let health = client.health
        do {
            let rows = try await client.probe()
            workerPinCheck = WorkerPinCheck(pid: health.pid, providers: rows, support: support)
        } catch {
            readError = AppModel.message(for: error)
        }
    }

    /// Version probe, plus what the displayed run observed when Core can tell (P1).
    public func probe() async {
        do { providers = try await client.probe() } catch { readError = AppModel.message(for: error) }
        guard client.health.supports("v1.providers") else { reports = nil; return }
        let run = model.run.flatMap { Int64($0.id) }
        do {
            reports = try await client.providers(run: run)
            reportsRun = run
        } catch {
            readError = AppModel.message(for: error)
        }
    }

    /// Reads the saved check, or with `refresh` checks every CLI again. Runs no model.
    public func checkCLIs(refresh: Bool) async {
        guard client.supportsCLICheck, !checkingCLIs else { return }
        checkingCLIs = true
        defer { checkingCLIs = false }
        do {
            cliStatus = try await client.cliStatus(refresh: refresh)
            readError = nil
            let run = model.run.flatMap { Int64($0.id) }
            if let run, client.health.supports("v1.providers") {
                reports = try? await client.providers(run: run)
                reportsRun = run
            }
            // A new check can change a CLI's version, so catalogs are read again when next needed.
            if refresh { catalogs = [:] }
        } catch {
            readError = AppModel.message(for: error)
        }
    }

    /// One CLI's catalog, read once per window unless `refresh` asks Core to scan again.
    @discardableResult
    public func catalog(for runtime: Runtime, refresh: Bool = false) async -> CoreIPC.ModelCatalog? {
        guard client.supportsModelCatalog else { return nil }
        if !refresh, let cached = catalogs[runtime] { return cached }
        guard !catalogLoading.contains(runtime) else { return nil }
        catalogLoading.insert(runtime)
        defer { catalogLoading.remove(runtime) }
        do {
            let catalog = try await client.models(provider: runtime, refresh: refresh)
            catalogs[runtime] = catalog
            return catalog
        } catch {
            readError = AppModel.message(for: error)
            return nil
        }
    }

    /// Read-only skill, MCP and plugin inventory for this project and a complete team.
    public func inventory(team: [CoreIPC.Agent]?) async throws -> CoreIPC.Extensions {
        try await client.extensions(project: canonicalProject, team: team)
    }

    public func team(named name: String) async -> [CoreIPC.Agent]? {
        do {
            let team = try await client.team(name)
            presetRuntimes = Set(team.flatMap { agent in
                agent.connection == "cli" ? [agent.provider] + (agent.fallbackClis ?? []).map(\.provider) : []
            })
            return team
        } catch { readError = AppModel.message(for: error); return nil }
    }

    /// Saves a complete preset for future runs. Active runs keep their frozen team.
    @discardableResult
    public func saveTeam(_ name: String, team: [CoreIPC.Agent]) async -> Bool {
        do {
            try await client.saveTeam(name, team: team)
            teams = try await client.teams()
            readError = nil
            return true
        } catch IPCError.remote(_, let message) where DiscoveryText.catalogIssue(message) != nil {
            // Core names a stale model or effort in English; say it in Vietnamese.
            readError = DiscoveryText.catalogIssue(message)
            return false
        } catch {
            readError = AppModel.message(for: error)
            return false
        }
    }

    /// Switch to a run from history. Core restores its gate; nothing is dispatched.
    /// - Parameter remembers: whether the project opens on this run next time.
    public func open(run id: Int64, remembers: Bool = true) async {
        opening = id
        defer { if opening == id { opening = nil } }
        guard await model.perform({ _ in try await self.session.attach(runID: id) }) else { return }
        let before = canonicalProject
        project = await session.projectURL
        if remembers { Self.remember(id, project: canonicalProject) }
        // History is filtered by project, so another project's run brings its own list.
        if canonicalProject != before {
            discoveryCache?.setProject(canonicalProject)
            if filtersByProject { await loadHistory(reset: true) }
            await discovery?.loadThreads(reset: true)
        }
    }

    public func open(project url: URL) async {
        guard await model.perform({ _ in try await self.session.openProject(at: url) }) else { return }
        project = url
        model.reset()
        discoveryCache?.setProject(canonicalProject)
        await loadHistory(reset: true)
        await loadProjects(reset: true)
        await discovery?.loadThreads(reset: true)
    }

    public func createRun(_ draft: RunDraft) async -> Bool {
        guard await model.perform({ _ in _ = try await self.session.createRun(draft) }) else { return false }
        RunDefaults(accepted: draft, previous: .load(project: canonicalProject))?.save(project: canonicalProject)
        if draft.mode == .coordinate { remember(autonomy: draft.autonomy) }
        await afterLaunch()
        return true
    }

    /// P6: only after the person asks. Opens the child, whose own gates start fresh.
    public func recoverSession(wave: CoreIPC.RecoveryWave? = nil) async {
        guard let runID = model.run?.id else { return }
        guard await model.perform({ _ in _ = try await self.session.recoverSession(runID: runID, wave: wave) }) else { return }
        await afterLaunch()
    }

    public func retryRun(shareHandoff: Bool) async {
        guard let runID = model.run?.id else { return }
        guard await model.perform({ _ in _ = try await self.session.retryRun(runID: runID, shareHandoff: shareHandoff) }) else { return }
        await afterLaunch()
    }

    private func afterLaunch() async {
        try? await session.refresh()
        if let id = await session.displayedRunID { Self.remember(id, project: canonicalProject) }
        await loadHistory(reset: true)
        await loadProjects(reset: true)
    }

    /// Reads the run a conversation is on, so its cards can show. Reading an old one must not replace
    /// the unfinished run the project reopens on.
    func showRun(of snapshot: CoreIPC.DiscoverySnapshot) async {
        guard let run = snapshot.currentRun else { return }
        let shown = model.run.flatMap { Int64($0.id) }
        if let shown, RunPlace.shows(run: shown, parent: model.desktop?.facts.parent, in: snapshot) {
            Self.remember(thread: snapshot.thread, of: shown, project: canonicalProject)
            return
        }
        guard opening != run, discovery?.isHandingOver != true else { return }
        let status = snapshot.runs?.first { $0.id == run }?.status
        await open(run: run, remembers: status.map(RustWindow.reopens) ?? true)
    }

    /// The conversation of the run on display: the open one, or the one it was last shown in.
    func thread(of run: Int64) -> Int64? {
        if let snapshot = discoveryCache?.snapshot, RunPlace.owns(run: run, parent: nil, in: snapshot) { return snapshot.thread }
        let saved = UserDefaults.standard.dictionary(forKey: Self.threadKey(canonicalProject)) as? [String: Int64]
        return saved?["run"] == run ? saved?["thread"] : nil
    }

    nonisolated static func threadKey(_ project: String) -> String { "omni.native.lastThread." + project }

    static func remember(thread: Int64, of run: Int64, project: String) {
        UserDefaults.standard.set(["run": run, "thread": thread], forKey: threadKey(project))
    }

    nonisolated static func key(_ project: String) -> String { "omni.native.lastRun." + project }

    static func remember(_ id: Int64, project: String) {
        UserDefaults.standard.set(id, forKey: key(project))
    }

    static func lastRun(project: String) -> Int64? {
        (UserDefaults.standard.object(forKey: key(project)) as? NSNumber)?.int64Value
    }
}
