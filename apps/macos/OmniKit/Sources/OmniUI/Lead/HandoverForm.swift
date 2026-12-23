import Foundation
import Observation
import OmniCore

/// The first thing that still stops a hand-over, and where to fix it.
struct HandoverIssue: Equatable {
    enum Fix: Equatable { case createTeam, editTeam, editText, chooseTest, chooseWorkers, openRun(Int64) }
    let text: String
    let fix: Fix

    /// Core checks all of this again. Naming it here means the button never fails for a known reason.
    static func first(order: CoreIPC.HandoverOrder, preset: [CoreIPC.Agent], teams: [String], lead: CoreIPC.LeadRequirement,
                      catalogs: [Runtime: CoreIPC.ModelCatalog], hasTest: Bool, activeRun: Int64?) -> HandoverIssue? {
        if teams.isEmpty { return .init(text: "Chưa có đội nào để giao việc.", fix: .createTeam) }
        if !preset.contains(where: { $0.keeps(lead) }) {
            return .init(text: "Chưa có đội nào do \(DiscoveryText.leadLine(lead)) làm Lead.", fix: .createTeam)
        }
        if !order.design.isNonBlank { return .init(text: "Điền đủ mục tiêu, cách làm và điều kiện xong.", fix: .editText) }
        if !order.design.fitsByteLimit {
            return .init(text: "Nội dung dài \(order.design.sharedGoalBytes) byte, tối đa \(CoreIPC.maxDiscoveryTextBytes).", fix: .editText)
        }
        if order.test.isEmpty { return .init(text: "Chọn tệp test để kiểm kết quả.", fix: .chooseTest) }
        if !hasTest { return .init(text: "Không thấy tệp \(order.test) trong dự án.", fix: .chooseTest) }
        if !(1...4).contains(order.workers.count) { return .init(text: "Chọn từ 1 đến 4 worker.", fix: .chooseWorkers) }
        if let issue = DiscoveryText.developIssue(team: order.team, test: order.test) {
            return .init(text: issue, fix: DiscoveryText.sourceLanguage(order.test) == nil ? .chooseTest : .editTeam)
        }
        if let issue = order.team.lazy.compactMap({ CoreIPC.ModelOption.problem($0, catalogs: catalogs) }).first {
            return .init(text: issue, fix: .editTeam)
        }
        // Last: the card can be prepared while the other run finishes.
        if let activeRun {
            return .init(text: "Run #\(activeRun) của dự án chưa xong. Mỗi dự án chỉ chạy một run một lúc.", fix: .openRun(activeRun))
        }
        return nil
    }
}

/// The talk with each finished hand-over as one line. Core keeps every step.
enum HandoverTalk {
    struct Row: Identifiable {
        let entry: CoreIPC.DiscoveryEntry
        /// Who the work went to, on the line that started the run.
        var team: String?
        var id: Int64 { entry.version }
    }

    static func rows(_ entries: [CoreIPC.DiscoveryEntry]) -> [Row] {
        var rows: [Row] = []
        for entry in entries {
            var row = Row(entry: entry)
            if entry.op == "design_start_plan", entry.state == "done" {
                while let last = rows.last?.entry, last.state == "done" {
                    if last.op == "team_propose", let workers = last.selectedWorkers {
                        if row.team == nil { row.team = ([last.presetName ?? "—"] + [workers.joined(separator: ", ")]).joined(separator: " · ") }
                    } else if last.op != "design_decide" || last.designDecision != .approve {
                        break
                    }
                    rows.removeLast()
                }
            }
            rows.append(row)
        }
        return rows
    }
}

enum HandoverTeam {
    /// Saved teams in the order to try: the one Core reviewed here, the one picked in the message box,
    /// the project's last run, then the rest. A deleted team is skipped.
    static func candidates(reviewed: String?, picked: String?, lastRun: String?, teams: [String]) -> [String] {
        var seen = Set<String>()
        return ([reviewed, picked, lastRun].compactMap { $0 } + teams).filter { teams.contains($0) && seen.insert($0).inserted }
    }

    /// A file inside the project, as the relative path Core stores. Nil outside it.
    static func relative(_ file: URL, to project: String) -> String? {
        let root = URL(filePath: project).resolvingSymlinksInPath().pathComponents
        // Only the folder is resolved: a linked file keeps the name the project uses.
        let path = file.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents + [file.lastPathComponent]
        guard path.count > root.count, path.starts(with: root) else { return nil }
        return path.dropFirst(root.count).joined(separator: "/")
    }
}

extension HandoverTeam {
    /// Whether the relative path names a file of the project now. Core reads it again when the run starts.
    static func hasFile(_ path: String, in project: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: project + "/" + path, isDirectory: &isFolder) && !isFolder.boolValue
    }
}

/// What the hand-over card shows and sends: the text, the team, its workers and the test.
@MainActor
@Observable
final class HandoverForm {
    var design = CoreIPC.DesignProposal()
    var isEditing = false
    private(set) var preset = ""
    var workers: Set<String> = []
    var test = ""
    var workerQuestions = false
    var executionPolicy: CoreIPC.ExecutionPolicy?
    var autonomy: CoreIPC.Autonomy?
    /// Every saved team that keeps this conversation's Lead. Core refuses the others.
    private(set) var teams: [String: [CoreIPC.Agent]] = [:]
    /// False until the saved teams are read once, so the card does not ask for a team it has not looked for.
    private(set) var isLoaded = false
    @ObservationIgnored private var syncedAssembly: String?

    var team: [CoreIPC.Agent] { teams[preset] ?? [] }
    var teamWorkers: [CoreIPC.Agent] { team.filter { $0.role == .worker } }

    var order: CoreIPC.HandoverOrder {
        .init(design: design, preset: preset, team: team, workers: workers, test: test,
              workerQuestions: workerQuestions, executionPolicy: .composed(executionPolicy, autonomy: autonomy))
    }

    func showDesign(_ saved: CoreIPC.DiscoveryDesign?) {
        guard let saved else { return }
        design = .init(from: saved)
    }

    /// Reads the saved teams, then the team and test this project used last.
    func load(_ workspace: WorkspaceModel, snapshot: CoreIPC.DiscoverySnapshot) async {
        let names = workspace.teams
        var fitting: [String: [CoreIPC.Agent]] = [:]
        var wasRead = names.isEmpty
        for name in names {
            guard let saved = try? await workspace.client.team(name) else { continue }
            wasRead = true
            if saved.contains(where: { $0.keeps(snapshot.leadRequirement) }), saved.allSatisfy({ $0.connection == "cli" }) {
                fitting[name] = saved
            }
        }
        // Core did not answer: keep what the card shows instead of claiming there is no team.
        guard wasRead, !Task.isCancelled else { return }
        teams = fitting
        let lastRun = RunDefaults.load(project: workspace.canonicalProject)
        if test.isEmpty { test = lastRun?.test ?? "" }
        if !isLoaded { autonomy = workspace.startingAutonomy }
        if fitting[preset] == nil {
            let names = HandoverTeam.candidates(
                reviewed: snapshot.assembly?.preset, picked: ChatDefaults.load(project: workspace.canonicalProject)?.team,
                lastRun: lastRun?.preset, teams: names)
            choose(names.first { fitting[$0] != nil } ?? "")
        } else {
            workers.formIntersection(teamWorkers.map(\.name))
            if workers.isEmpty { choose(preset) }
        }
        showAssembly(snapshot.assembly)
        isLoaded = true
        await readCatalogs(workspace)
    }

    func choose(_ name: String) {
        preset = name
        workers = Set(teamWorkers.prefix(4).map(\.name))
    }

    /// Model checks and the sidebar's CLI warning follow the chosen team.
    func readCatalogs(_ workspace: WorkspaceModel) async {
        guard !preset.isEmpty, await workspace.team(named: preset) != nil else { return }
        for runtime in workspace.presetRuntimes { await workspace.catalog(for: runtime) }
    }

    /// Takes over a team Core just reviewed, such as the Lead's own suggestion, once per review.
    func showAssembly(_ assembly: CoreIPC.DiscoveryAssembly?) {
        guard let assembly, assembly.digest != syncedAssembly, teams[assembly.preset] != nil else { return }
        syncedAssembly = assembly.digest
        preset = assembly.preset
        workers = Set(assembly.team.filter { $0.role == .worker }.map(\.name)).intersection(teamWorkers.map(\.name))
        test = assembly.test
        workerQuestions = assembly.workerQuestions == true
        // The profile stays the person's own: a review from before profiles would otherwise drop it unseen.
        let choices = assembly.executionPolicy?.choices.withoutAutonomy
        executionPolicy = choices == CoreIPC.ExecutionPolicy().choices ? nil : choices
    }
}
