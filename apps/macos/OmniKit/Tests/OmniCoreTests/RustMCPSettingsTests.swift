import Foundation
import Testing
@testable import OmniCore

/// Use a disposable provider declaration and private Core. Never launch the server.
struct RustMCPSettingsTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
    func passiveDiscoveryAndProjectImport() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"]))
        let files = FileManager.default
        let directory = URL(filePath: "/private/tmp/mcp-" + UUID().uuidString)
        let home = directory.appendingPathComponent("state")
        let project = directory.appendingPathComponent("project")
        let other = directory.appendingPathComponent("other")
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        for path in [project, other] {
            try files.createDirectory(at: path, withIntermediateDirectories: false)
        }
        let config = directory.appendingPathComponent(".claude.json")
        let data = Data(#"{"mcpServers":{"docs":{"url":"https://example.org/mcp","headers":{"Authorization":"fixture-only"}}}}"#.utf8)
        try data.write(to: config)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        let process = Process()
        process.executableURL = root.appendingPathComponent("target/debug/omni-core")
        process.arguments = ["serve"]
        process.environment = ["HOME": directory.path, "OMNI_NATIVE_HOME": home.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        defer { await process.stop() }
        for _ in 0..<100 where !files.fileExists(atPath: home.appendingPathComponent("core.sock").path) {
            try await Task.sleep(for: .milliseconds(40))
        }
        let client = try await RustCoreClient.connect(home: home)
        try #require(client.supportsMCPGateway)
        let snapshot = try await client.mcpInventory(project: project.path)
        #expect(snapshot.servers.isEmpty)
        #expect(snapshot.limit == 3)
        let server = try #require(snapshot.found.first)
        #expect(server.headers == ["Authorization"])
        #expect(server.name == "docs")
        try await client.configureMCP(.init(project: project.path, action: .import, server: server))
        let imported = try await client.mcpInventory(project: project.path)
        let entry = try #require(imported.servers.first)
        #expect(entry.id == server.id)
        #expect(!entry.enabled && entry.roles.isEmpty && entry.grants.isEmpty)
        #expect(imported.found.isEmpty)
        #expect(try await client.mcpInventory(project: other.path).servers.isEmpty)
        #expect(try Data(contentsOf: config) == data)
    }
}
