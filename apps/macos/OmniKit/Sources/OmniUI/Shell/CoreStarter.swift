import Foundation
import OmniCore

/// The launcher refused or failed. `detail` is its own last line.
struct CoreStartError: Error, Equatable {
    let detail: String
}

/// Starts the Core that the beta package installed, so nobody needs Terminal for it.
/// The launcher verifies Core's digest and reuses the PATH saved at install time.
struct CoreStarter: Equatable, Sendable {
    let launcher: URL

    static let forThisApp = resolve(bundleID: Bundle.main.bundleIdentifier, environment: ProcessInfo.processInfo.environment)

    /// Nil outside the installed beta. A custom Core home stays under the person's control.
    static func resolve(bundleID: String?, environment: [String: String]) -> CoreStarter? {
        guard bundleID == LaunchStart.betaBundleID, environment["OMNI_NATIVE_HOME"] == nil,
              let home = environment["HOME"], home.hasPrefix("/") else { return nil }
        let launcher = URL(filePath: home).appending(path: "Library/Application Support/OmniNative/Beta/omni-beta")
        return FileManager.default.isExecutableFile(atPath: launcher.path) ? CoreStarter(launcher: launcher) : nil
    }

    /// Returns once Core answers. Windows that open together share one start.
    func start() async throws {
        try await Starts.shared.run(launcher)
    }

    private actor Starts {
        static let shared = Starts()
        private var running: [URL: Task<Void, any Error>] = [:]

        func run(_ launcher: URL) async throws {
            if let task = running[launcher] { return try await task.value }
            let task = Task {
                let (status, output) = try await BetaUpdater.run("/bin/bash", [launcher.path, "restart-after-update"])
                guard status == 0 else {
                    let line = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                    throw CoreStartError(detail: String(line.replacing("omni-beta: ", with: "", maxReplacements: 1).prefix(400)))
                }
            }
            running[launcher] = task
            defer { running[launcher] = nil }
            try await task.value
        }
    }
}

enum CoreLink {
    /// Connects, starting the installed Core first when nothing answers.
    static func connect(home: URL? = nil, starter: CoreStarter? = .forThisApp) async throws -> RustCoreClient {
        do {
            return try await RustCoreClient.connect(home: home)
        } catch where isAbsent(error) {
            guard let starter else { throw error }
            try await starter.start()
            return try await RustCoreClient.connect(home: home)
        }
    }

    /// No socket, or no Core home yet. Any answer from Core, even a refusal, means it runs.
    static func isAbsent(_ error: any Error) -> Bool {
        switch error {
        case IPCError.transport, IPCError.unsafeHome: true
        default: false
        }
    }
}

/// Why Omni could not open, in words for the person, with the raw detail kept for a report.
struct CoreProblem: Equatable, Sendable {
    let reason: String
    let detail: String

    init(_ error: any Error, home: String = NSHomeDirectory()) {
        let raw: String
        if let failed = error as? CoreStartError {
            reason = "Omni không khởi động được phần chạy nền."
            raw = failed.detail
        } else {
            reason = error.localizedDescription
            raw = String(describing: error)
        }
        detail = raw.replacing(home, with: "~")
    }
}
