import Foundation
import OmniCore
import Testing
@testable import OmniUI

/// Starting the installed Core from the app. A throwaway script stands in for `omni-beta`.
@Suite struct CoreStarterTests {
    private func folder() throws -> URL {
        let url = URL(filePath: "/private/tmp").appendingPathComponent("starter-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func launcher(in folder: URL, _ body: String) throws -> URL {
        let url = folder.appendingPathComponent("omni-beta")
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    @Test func onlyTheInstalledBetaStartsCore() throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let beta = LaunchStart.betaBundleID
        #expect(CoreStarter.resolve(bundleID: beta, environment: ["HOME": home.path]) == nil)

        let support = home.appendingPathComponent("Library/Application Support/OmniNative/Beta")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let installed = try launcher(in: support, "exit 0")
        let found = CoreStarter.resolve(bundleID: beta, environment: ["HOME": home.path])
        #expect(found?.launcher.path == installed.path)
        // Development builds and a custom Core home stay under the person's control.
        #expect(CoreStarter.resolve(bundleID: "dev.omni.native", environment: ["HOME": home.path]) == nil)
        #expect(CoreStarter.resolve(bundleID: beta, environment: ["HOME": home.path, "OMNI_NATIVE_HOME": "/x"]) == nil)
    }

    @Test func startReusesTheSavedPathCommandAndRunsOnce() async throws {
        let base = try folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let log = base.appendingPathComponent("calls")
        let starter = CoreStarter(launcher: try launcher(in: base, "echo \"$*\" >> '\(log.path)'; sleep 0.3"))
        // Several windows can open together. They share one start.
        async let a: Void = starter.start()
        async let b: Void = starter.start()
        _ = try await (a, b)
        #expect(try String(contentsOf: log, encoding: .utf8) == "restart-after-update\n")
        try await starter.start()
        #expect(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count == 2)
    }

    @Test func aFailedStartKeepsTheLaunchersReason() async throws {
        let base = try folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let starter = CoreStarter(launcher: try launcher(in: base, "echo noise; echo 'omni-beta: Core abc is missing.' >&2; exit 1"))
        await #expect(throws: CoreStartError(detail: "Core abc is missing.")) { try await starter.start() }
    }

    @Test func connectStartsCoreOnlyWhenItDoesNotAnswer() async throws {
        let base = try folder()
        defer { try? FileManager.default.removeItem(at: base) }
        let log = base.appendingPathComponent("calls")
        let starter = CoreStarter(launcher: try launcher(in: base, "echo called >> '\(log.path)'"))
        let home = base.appendingPathComponent("absent")
        // Nothing listens there even after the start, so the connection error is what remains.
        await #expect(throws: (any Error).self) { _ = try await CoreLink.connect(home: home, starter: starter) }
        #expect(try String(contentsOf: log, encoding: .utf8) == "called\n")
        #expect(CoreLink.isAbsent(IPCError.transport(ECONNREFUSED)))
        #expect(CoreLink.isAbsent(IPCError.unsafeHome))
        #expect(!CoreLink.isAbsent(IPCError.incompatibleProtocol(2)))
        #expect(!CoreLink.isAbsent(IPCError.remote(code: 1, message: "x")))
    }

    @Test func problemDetailsHideTheHomeFolder() {
        let problem = CoreProblem(CoreStartError(detail: "Core at /Users/someone/x is missing"), home: "/Users/someone")
        #expect(problem.reason == "Omni không khởi động được phần chạy nền.")
        #expect(problem.detail == "Core at ~/x is missing")
        #expect(CoreProblem(IPCError.incompatibleProtocol(2), home: "/Users/someone").reason.contains("chưa hỗ trợ"))
    }
}
