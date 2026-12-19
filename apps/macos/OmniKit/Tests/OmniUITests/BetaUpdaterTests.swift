import Foundation
@testable import OmniUI
import Testing

/// Serves canned responses to a URLSession, keyed by URL.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (Int, Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = Self.responses[request.url?.absoluteString ?? ""] ?? (404, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private let prefix = UpdateSource.github.assetPrefix
private let sha = String(repeating: "a", count: 64)

private func releases(_ items: [(tag: String, draft: Bool, assets: [String])]) -> Data {
    let list: [[String: Any]] = items.map { item in
        ["tag_name": item.tag, "draft": item.draft, "body": "- notes for \(item.tag)",
         "assets": item.assets.map { ["name": ($0 as NSString).lastPathComponent, "browser_download_url": $0] }]
    }
    return try! JSONSerialization.data(withJSONObject: list)
}

private func record(build: Int, archive: String, sha: String = sha, version: String = "0.1.0-beta.20261219.abcdef0") -> Data {
    try! JSONSerialization.data(withJSONObject: ["schema": 1, "build": build, "version": version,
                                                 "archive": archive, "archive_sha256": sha])
}

@Suite(.serialized) struct BetaUpdaterTests {
    @Test func picksTheNewestCompleteBetaRelease() throws {
        let data = releases([
            ("beta-100", false, [prefix + "beta-100/update.json", prefix + "beta-100/omni-beta-100.zip"]),
            ("beta-300", true, [prefix + "beta-300/update.json", prefix + "beta-300/omni-beta-300.zip"]),
            ("beta-250", false, [prefix + "beta-250/omni-beta-250.zip"]),
            ("v3.2.0", false, [prefix + "v3.2.0/update.json", prefix + "v3.2.0/x.zip"]),
            ("beta-200", false, [prefix + "beta-200/update.json", prefix + "beta-200/omni-beta-200.zip"]),
        ])
        let candidate = try #require(try UpdateFeed.newest(releases: data, source: .github))
        #expect(candidate.build == 200)
        #expect(candidate.archiveName == "omni-beta-200.zip")
        #expect(candidate.notes == "- notes for beta-200")
    }

    @Test func ignoresAssetsOutsideTheRepository() throws {
        let data = releases([("beta-9", false, ["https://example.com/update.json", "https://example.com/a.zip"]),
                             ("beta-8", false, [prefix + "../evil/update.json", prefix + "beta-8/a.zip"])])
        #expect(try UpdateFeed.newest(releases: data, source: .github) == nil)
    }

    @Test func updateRecordMustMatchItsRelease() throws {
        let candidate = UpdateFeed.Candidate(build: 7, notes: "", update: URL(string: prefix + "beta-7/update.json")!,
                                             archive: URL(string: prefix + "beta-7/p.zip")!, archiveName: "p.zip")
        let release = try UpdateFeed.release(candidate, update: record(build: 7, archive: "p.zip"))
        #expect(release.build == 7 && release.archiveSHA256 == sha)
        for bad in [record(build: 8, archive: "p.zip"), record(build: 7, archive: "q.zip"),
                    record(build: 7, archive: "p.zip", sha: "ABC"), record(build: 7, archive: "p.zip", version: "1 && x"),
                    Data("{}".utf8)] {
            #expect(throws: UpdateError.self) { try UpdateFeed.release(candidate, update: bad) }
        }
    }

    @Test func tagsAndSources() {
        #expect(UpdateFeed.build(tag: "beta-1797687085") == 1797687085)
        #expect(UpdateFeed.build(tag: "beta-") == nil)
        #expect(UpdateFeed.build(tag: "beta-1e3") == nil)
        #expect(UpdateFeed.build(tag: "beta-١٢") == nil)
        #expect(UpdateSource.from(environment: [:]) == .github)
        #expect(UpdateSource.from(environment: ["OMNI_BETA_UPDATE_SOURCE": "https://evil.example"]) == .github)
        let local = UpdateSource.from(environment: ["OMNI_BETA_UPDATE_SOURCE": "http://127.0.0.1:8765"])
        #expect(local.releases.absoluteString == "http://127.0.0.1:8765/releases.json")
        #expect(local.assetPrefix == "http://127.0.0.1:8765/")
    }

    @Test @MainActor func checkReportsOnlyNewerBuilds() async throws {
        let list = releases([("beta-50", false, [prefix + "beta-50/update.json", prefix + "beta-50/p.zip"])])
        StubProtocol.responses = [UpdateSource.github.releases.absoluteString: (200, list),
                                  prefix + "beta-50/update.json": (200, record(build: 50, archive: "p.zip"))]
        let folder = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        let newer = BetaUpdater(installedBuild: 49, source: .github, betaFolder: folder, session: StubProtocol.session)
        #expect(try await newer.check()?.build == 50)
        let current = BetaUpdater(installedBuild: 50, source: .github, betaFolder: folder, session: StubProtocol.session)
        #expect(try await current.check() == nil)
        StubProtocol.responses[UpdateSource.github.releases.absoluteString] = (403, Data())
        await #expect(throws: UpdateError.self) { try await newer.check() }
    }

    @Test @MainActor func prepareVerifiesUnpacksAndAsksInstallSh() async throws {
        let work = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        let package = work.appending(path: "src/omni-beta-60")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data(#"{"build": 60}"#.utf8).write(to: package.appending(path: "manifest.json"))
        let script = package.appending(path: "install.sh")
        try Data("#!/bin/bash\n[ \"$1\" = --check ] && echo 'install: Core has 1 active run(s).' && exit 1\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let zip = work.appending(path: "p.zip")
        let (status, _) = try await BetaUpdater.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", package.path, zip.path])
        #expect(status == 0)
        let zipData = try Data(contentsOf: zip)
        let digest = try BetaUpdater.sha256(of: zip)
        StubProtocol.responses = [prefix + "beta-60/p.zip": (200, zipData)]
        let updater = BetaUpdater(installedBuild: 1, source: .github, betaFolder: work.appending(path: "Beta"),
                                  session: StubProtocol.session)
        let release = BetaRelease(build: 60, version: "v", notes: "", archive: URL(string: prefix + "beta-60/p.zip")!,
                                  archiveSHA256: digest)
        // install.sh --check refuses: the message reaches the tester without the "install:" prefix.
        await #expect(throws: UpdateError.installer("Core has 1 active run(s).")) { try await updater.prepare(release) }
        // A checksum mismatch stops before unpacking.
        let tampered = BetaRelease(build: 60, version: "v", notes: "", archive: release.archive, archiveSHA256: sha)
        await #expect(throws: UpdateError.package("Checksum của gói tải về không khớp update.json.")) {
            try await updater.prepare(tampered)
        }
        // A ready package comes back unpacked.
        try Data("#!/bin/bash\necho ready\n".utf8).write(to: script)
        let (again, _) = try await BetaUpdater.run("/bin/sh", ["-c", "rm '\(zip.path)' && ditto -c -k --keepParent '\(package.path)' '\(zip.path)'"])
        #expect(again == 0)
        StubProtocol.responses = [prefix + "beta-60/p.zip": (200, try Data(contentsOf: zip))]
        let ready = BetaRelease(build: 60, version: "v", notes: "", archive: release.archive,
                                archiveSHA256: try BetaUpdater.sha256(of: zip))
        let unpacked = try await updater.prepare(ready)
        #expect(unpacked.lastPathComponent == "omni-beta-60")
        #expect(FileManager.default.fileExists(atPath: unpacked.appending(path: "install.sh").path))
    }

    @Test @MainActor func updateErrorIsReadOnce() throws {
        let folder = URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Core has 2 active run(s).\n".utf8).write(to: folder.appending(path: "update-error"))
        let updater = BetaUpdater(installedBuild: 1, source: .github, betaFolder: folder)
        #expect(updater.takeUpdateError() == "Core has 2 active run(s).")
        #expect(updater.takeUpdateError() == nil)
    }
}
