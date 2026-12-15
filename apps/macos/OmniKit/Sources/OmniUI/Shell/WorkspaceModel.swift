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
    /// The last read that failed, in words for the person. Reads never start work.
    public private(set) var readError: String?
    @ObservationIgnored private var historyLoading = false
    @ObservationIgnored private var memoryCache: ProjectMemory?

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
    /// keeps the rows: the connection footer already reports the outage.
    public func refreshHistory() async {
        guard !historyLoading else { return }
        historyLoading = true
        defer { historyLoading = false }
        guard let page = try? await client.history(project: filtersByProject ? canonicalProject : nil) else { return }
        let older = page.count < 50 ? [] : history.filter { row in page.last.map { row.id < $0.id } ?? false }
        let merged = page + older
        if merged != history { history = merged }
    }

    /// Re-reads the newest history page while the window is open.
    func watchHistory(every interval: Duration = .seconds(3)) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            await refreshHistory()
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

    /// Read-only skill, MCP and plugin inventory for this project and a complete team.
    public func inventory(team: [CoreIPC.Agent]?) async throws -> CoreIPC.Extensions {
        try await client.extensions(project: canonicalProject, team: team)
    }

    public func team(named name: String) async -> [CoreIPC.Agent]? {
        do { return try await client.team(name) } catch { readError = AppModel.message(for: error); return nil }
    }

    /// Saves a complete preset for future runs. Active runs keep their frozen team.
    @discardableResult
    public func saveTeam(_ name: String, team: [CoreIPC.Agent]) async -> Bool {
        do {
            try await client.saveTeam(name, team: team)
            teams = try await client.teams()
            readError = nil
            return true
        } catch {
            readError = AppModel.message(for: error)
            return false
        }
    }

    /// Switch to a run from history. Core restores its gate; nothing is dispatched.
    public func open(run id: Int64) async {
        guard await model.perform({ _ in try await self.session.attach(runID: id) }) else { return }
        let before = canonicalProject
        project = await session.projectURL
        Self.remember(id, project: canonicalProject)
        // History is filtered by project, so another project's run brings its own list.
        if filtersByProject, canonicalProject != before { await loadHistory(reset: true) }
    }

    public func open(project url: URL) async {
        guard await model.perform({ _ in try await self.session.openProject(at: url) }) else { return }
        project = url
        model.reset()
        await loadHistory(reset: true)
        await loadProjects(reset: true)
    }

    public func createRun(_ draft: RunDraft) async -> Bool {
        guard await model.perform({ _ in _ = try await self.session.createRun(draft) }) else { return false }
        await afterLaunch()
        return true
    }

    /// P6: only after the person asks. Opens the child, whose own gates start fresh.
    public func recoverSession() async {
        guard let runID = model.run?.id else { return }
        guard await model.perform({ _ in _ = try await self.session.recoverSession(runID: runID) }) else { return }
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

    nonisolated static func key(_ project: String) -> String { "omni.native.lastRun." + project }

    static func remember(_ id: Int64, project: String) {
        UserDefaults.standard.set(id, forKey: key(project))
    }

    static func lastRun(project: String) -> Int64? {
        (UserDefaults.standard.object(forKey: key(project)) as? NSNumber)?.int64Value
    }
}
