import Foundation
import OmniCore
import SwiftUI

/// A real Rust Core window. Opened from a project folder, or from launch variables during development.
/// Never substitutes sample data after an IPC failure.
public struct RustWindow: View {
    public static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["OMNI_NATIVE_PROJECT"] != nil || env["OMNI_NATIVE_RUN_ID"] != nil
    }

    struct WindowSession {
        let core: RustSession
        let model: AppModel
        let workspace: WorkspaceModel
        let project: URL
        let preset: Preset
    }

    private let project: URL?
    @State private var session: WindowSession?
    @State private var failure: CoreProblem?
    @State private var attempt = 0

    /// - Parameter project: a folder chosen with Mở dự án. Nil reads the launch variables.
    public init(project: URL? = nil) {
        self.project = project
    }

    public var body: some View {
        Group {
            if let session {
                RunWindow(model: session.model, projectName: session.workspace.projectName, preset: session.preset,
                          workspace: session.workspace)
                    .task { await session.core.watch() }
                    .task {
                        session.workspace.callCenter.opened(session.workspace)
                        await session.workspace.reload()
                        await session.workspace.watchHistory()
                        // The loop ends only when the window closes.
                        session.workspace.callCenter.closed(session.workspace)
                    }
                    .onChange(of: session.workspace.project, initial: true) {
                        // Launch variables name a development project, which must not replace the person's own.
                        if project != nil { LastProject.save(session.workspace.canonicalProject) }
                    }
            } else if let failure {
                CoreProblemView(problem: failure) { self.failure = nil; attempt += 1 }
                    .frame(minWidth: 560, minHeight: 460)
            } else {
                ProgressView("Đang chuẩn bị…")
                    .frame(minWidth: 560, minHeight: 460)
            }
        }
        .task(id: attempt) {
            guard session == nil else { return }
            do {
                if let project { session = try await Self.open(project) }
                else { session = try await Self.connect(ProcessInfo.processInfo.environment) }
            } catch { failure = CoreProblem(error) }
        }
    }

    /// A run that still works or waits for the person reopens by itself. Finished work stays in the sidebar.
    nonisolated static func reopens(_ status: String) -> Bool {
        ["running", "paused", "cancelling", "awaiting_human"].contains(status)
    }

    /// Open a project folder, on its last run while that one is unfinished. Never starts work.
    @MainActor
    static func open(_ project: URL, home: URL? = nil) async throws -> WindowSession {
        let client = try await CoreLink.connect(home: home)
        let core = try RustSession(client: client, project: project, preset: "", team: [])
        let window = make(core: core, project: project, name: project.lastPathComponent, team: [])
        if let id = WorkspaceModel.lastRun(project: window.workspace.canonicalProject),
           let last = try? await client.run(id), last.project == window.workspace.canonicalProject, reopens(last.status) {
            try await core.attach(runID: id)
        }
        return window
    }

    @MainActor
    static func connect(_ env: [String: String], home: URL? = nil) async throws -> WindowSession {
        let client = try await RustCoreClient.connect(home: home)
        let project: URL
        let name: String
        let team: [CoreIPC.Agent]
        let mode: CoreIPC.Mode
        let runID: Int64?
        if let raw = env["OMNI_NATIVE_RUN_ID"] {
            guard let id = Int64(raw), id > 0 else { throw IPCError.invalidRequest }
            let run = try await client.run(id)
            runID = id
            project = URL(filePath: run.project)
            name = "Run #\(id)"
            team = run.team
            mode = run.rehearsal ? .live : run.mode
        } else {
            guard let path = env["OMNI_NATIVE_PROJECT"], path.hasPrefix("/"),
                  let preset = env["OMNI_NATIVE_PRESET"], !preset.isEmpty else { throw IPCError.invalidRequest }
            runID = nil
            project = URL(filePath: path)
            name = preset
            team = try await client.team(preset)
            switch (env["OMNI_NATIVE_MODE"] ?? "live", env["OMNI_NATIVE_TEST"]) {
            case ("coordinate", let test?): mode = .coordinate(test: test)
            case ("develop", let test?): mode = .develop(test: test)
            case ("live", nil): mode = .live
            default: throw IPCError.invalidRequest
            }
        }
        let core = try RustSession(client: client, project: project, preset: name, team: team, mode: mode,
                                   runID: runID, manualRecovery: env["OMNI_NATIVE_MANUAL_RECOVERY"] == "1")
        let window = make(core: core, project: project, name: name, team: team)
        try await core.refresh()
        return window
    }

    @MainActor
    private static func make(core: RustSession, project: URL, name: String, team: [CoreIPC.Agent]) -> WindowSession {
        let model = AppModel(core: core)
        model.startListening()
        let roles = team.map { agent in
            RolePermissions(role: agent.name, runtime: agent.provider,
                            skills: Dictionary((agent.skills ?? []).map { ($0, true) }, uniquingKeysWith: { first, _ in first }),
                            mcp: [:], plugins: [:])
        }
        let workspace = WorkspaceModel(session: core, model: model, project: project)
        return WindowSession(core: core, model: model, workspace: workspace, project: project,
                             preset: Preset(id: name, name: name, roles: roles))
    }
}
