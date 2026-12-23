import Foundation

/// What the Mac shows outside Omni's windows.
@MainActor
protocol RunCallDesk: AnyObject {
    func askPermission()
    func post(_ call: RunCall)
    func withdraw(run: Int64)
    func showBadge(_ count: Int)
    /// Keeps the reads on time while a run works behind other apps.
    func keepReading(_ isWorking: Bool)
}

extension RunCallDesk {
    func keepReading(_ isWorking: Bool) {}
}

/// Collects the calls of every project window, announces each once and counts them on the Dock.
@MainActor
final class RunCallCenter {
    static let shared = RunCallCenter(desk: SystemDesk.forThisApp())

    private struct Entry {
        var calls: [RunCall]
        var inView: Int64?
        var isWorking: Bool
    }

    private let desk: (any RunCallDesk)?
    private var entries: [ObjectIdentifier: Entry] = [:]
    /// Calls announced, or first met on screen.
    private var known: Set<String> = []
    /// Endings the person has looked at.
    private var seen: Set<String> = []
    private var posted: Set<Int64> = []
    private var askedPermission = false

    /// Project windows on screen, and closed ones still followed until their run ends.
    private var windows: [ObjectIdentifier: WorkspaceModel] = [:]
    private var followers: [ObjectIdentifier: (workspace: WorkspaceModel, task: Task<Void, Never>)] = [:]
    private var pending: (project: String, run: Int64)?
    /// Opens a project window. Set by the first window, because only a view can open one.
    var openProject: ((URL) -> Void)?

    private let interval: Duration

    init(desk: (any RunCallDesk)?, every interval: Duration = .seconds(3)) {
        self.desk = desk
        self.interval = interval
    }

    /// - Parameter inView: the run shown by this window while it is the active one.
    func update(_ owner: AnyObject, calls: [RunCall], inView: Int64?, isWorking: Bool = false) {
        entries[ObjectIdentifier(owner)] = Entry(calls: calls, inView: inView, isWorking: isWorking)
        if isWorking, !askedPermission {
            askedPermission = true
            desk?.askPermission()
        }
        settle()
    }

    func remove(_ owner: AnyObject) {
        entries[ObjectIdentifier(owner)] = nil
        settle()
    }

    private func settle() {
        let calls = Dictionary(entries.values.flatMap(\.calls).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let inView = Set(entries.values.compactMap(\.inView))
        known.formIntersection(calls.keys)
        seen.formIntersection(calls.keys)
        for call in calls.values.sorted(by: { $0.run < $1.run }) {
            let isInView = inView.contains(call.run)
            if isInView, !call.kind.isDecision { seen.insert(call.id) }
            guard known.insert(call.id).inserted, !isInView, !call.isQuiet else { continue }
            posted.insert(call.run)
            desk?.post(call)
        }
        let waiting = Set(calls.values.map(\.run))
        for run in posted where !waiting.contains(run) || inView.contains(run) {
            posted.remove(run)
            desk?.withdraw(run: run)
        }
        desk?.showBadge(Set(calls.values.filter { $0.kind.isDecision || !seen.contains($0.id) }.map(\.run)).count)
        desk?.keepReading(entries.values.contains(where: \.isWorking))
    }

    // MARK: Windows

    /// A window opened on a project. It takes over from a closed one that was still followed.
    func opened(_ workspace: WorkspaceModel) {
        windows[ObjectIdentifier(workspace)] = workspace
        if let request = pending, request.project == workspace.canonicalProject {
            pending = nil
            workspace.runToShow = request.run
        }
    }

    /// The first complete read of a new window replaces what a closed one on the same project knew.
    func releaseFollower(of workspace: WorkspaceModel) {
        for (id, follower) in followers where follower.workspace.canonicalProject == workspace.canonicalProject {
            follower.task.cancel()
            followers[id] = nil
            entries[id] = nil
        }
    }

    /// Closing a window does not stop its run, so the run can still call.
    func closed(_ workspace: WorkspaceModel) {
        let id = ObjectIdentifier(workspace)
        guard windows.removeValue(forKey: id) != nil else { return }
        let isShownElsewhere = windows.values.contains { $0.canonicalProject == workspace.canonicalProject }
        guard workspace.hasOpenRuns, !isShownElsewhere else { return remove(workspace) }
        workspace.look(at: nil)
        followers[id] = (workspace, Task { [interval] in
            while !Task.isCancelled, workspace.hasOpenRuns {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await workspace.refreshHistory()
                guard !Task.isCancelled else { return }
                await workspace.readCalls()
            }
        })
    }

    /// The person clicked a notification.
    func show(run: Int64, project: String) {
        if let window = windows.values.first(where: { $0.canonicalProject == project }) {
            window.runToShow = run
        } else {
            pending = (project, run)
            openProject?(URL(filePath: project, directoryHint: .isDirectory))
        }
    }
}
