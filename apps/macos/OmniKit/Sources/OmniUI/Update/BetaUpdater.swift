import CryptoKit
import Foundation

/// A published beta: a GitHub prerelease tagged beta-<build> carrying update.json and the package zip.
public struct BetaRelease: Equatable, Sendable {
    public let build: Int
    public let version: String
    public let notes: String
    public let archive: URL
    public let archiveSHA256: String
}

/// Where updates come from. Production reads this repository's GitHub releases.
public struct UpdateSource: Equatable, Sendable {
    public let releases: URL
    /// Every asset URL must start with this.
    public let assetPrefix: String

    public static let github = UpdateSource(
        releases: URL(string: "https://api.github.com/repos/TAV99/omni-coder-kit/releases?per_page=30")!,
        assetPrefix: "https://github.com/TAV99/omni-coder-kit/releases/download/")

    /// OMNI_BETA_UPDATE_SOURCE=http://127.0.0.1:PORT serves releases.json and its assets for local checks.
    public static func from(environment: [String: String]) -> UpdateSource {
        guard let base = environment["OMNI_BETA_UPDATE_SOURCE"],
              let url = URL(string: base), url.scheme == "http", url.host == "127.0.0.1", url.path.isEmpty,
              let releases = URL(string: base + "/releases.json") else { return .github }
        return UpdateSource(releases: releases, assetPrefix: base + "/")
    }
}

public enum UpdateError: LocalizedError, Equatable {
    case network(String)
    case feed(String)
    case package(String)
    case installer(String)

    public var errorDescription: String? {
        switch self {
        case .network(let detail): "Không kết nối được GitHub. \(detail)"
        case .feed(let detail): "Thông tin bản cập nhật không hợp lệ. \(detail)"
        case .package(let detail): "Gói cập nhật không dùng được. \(detail)"
        case .installer(let detail): "Chưa thể cập nhật. \(detail)"
        }
    }
}

/// Reads the release list and update.json. Pure, so tests can feed it recorded JSON.
public enum UpdateFeed {
    public struct Candidate: Equatable, Sendable {
        public let build: Int
        public let notes: String
        public let update: URL
        public let archive: URL
        public let archiveName: String
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool?
        let body: String?
        let assets: [Asset]
    }

    private struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }

    private struct Record: Decodable {
        let schema: Int
        let build: Int
        let version: String
        let archive: String
        let archive_sha256: String
    }

    /// The newest non-draft release tagged beta-<build> that carries update.json and a zip.
    public static func newest(releases data: Data, source: UpdateSource) throws -> Candidate? {
        let releases: [Release]
        do { releases = try JSONDecoder().decode([Release].self, from: data) }
        catch { throw UpdateError.feed("Danh sách release không đọc được.") }
        var best: Candidate?
        for release in releases where release.draft != true {
            guard let build = build(tag: release.tag_name), build > (best?.build ?? 0),
                  let update = release.assets.first(where: { $0.name == "update.json" }),
                  let zip = release.assets.first(where: { $0.name.hasSuffix(".zip") }),
                  let updateURL = asset(update.browser_download_url, source),
                  let zipURL = asset(zip.browser_download_url, source) else { continue }
            best = Candidate(build: build, notes: String((release.body ?? "").prefix(1200)),
                             update: updateURL, archive: zipURL, archiveName: zip.name)
        }
        return best
    }

    /// Checks update.json against the release it came from.
    public static func release(_ candidate: Candidate, update data: Data) throws -> BetaRelease {
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else {
            throw UpdateError.feed("update.json không đọc được.")
        }
        guard record.schema == 1, record.build == candidate.build, record.archive == candidate.archiveName,
              record.archive_sha256.count == 64,
              record.archive_sha256.allSatisfy({ "0123456789abcdef".contains($0) }),
              (1...64).contains(record.version.count),
              record.version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) })
        else { throw UpdateError.feed("update.json không khớp với release beta-\(candidate.build).") }
        return BetaRelease(build: record.build, version: record.version, notes: candidate.notes,
                           archive: candidate.archive, archiveSHA256: record.archive_sha256)
    }

    static func build(tag: String) -> Int? {
        guard tag.hasPrefix("beta-") else { return nil }
        let digits = tag.dropFirst(5)
        guard (1...12).contains(digits.count), digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { return nil }
        return Int(digits)
    }

    private static func asset(_ string: String, _ source: UpdateSource) -> URL? {
        guard string.hasPrefix(source.assetPrefix), !string.contains(".."), let url = URL(string: string) else { return nil }
        return url
    }
}

/// Checks for, downloads and hands over beta updates. The installed beta's install.sh does the install:
/// it waits for the app to quit, stops an idle Core, backs up the store, installs and reopens the app.
@MainActor
public final class BetaUpdater {
    public let installedBuild: Int
    public let source: UpdateSource
    /// ~/Library/Application Support/OmniNative/Beta, the folder install.sh writes.
    public let betaFolder: URL
    public private(set) var busy = false
    private let session: URLSession

    public init(installedBuild: Int, source: UpdateSource, betaFolder: URL, session: URLSession = .shared) {
        self.installedBuild = installedBuild
        self.source = source
        self.betaFolder = betaFolder
        self.session = session
    }

    /// The updater for this app, or nil outside the beta build.
    public static func forThisApp() -> BetaUpdater? {
        guard Bundle.main.bundleIdentifier == LaunchStart.betaBundleID else { return nil }
        let env = ProcessInfo.processInfo.environment
        let home = URL(filePath: env["HOME"] ?? NSHomeDirectory(), directoryHint: .isDirectory)
        let build = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
        return BetaUpdater(installedBuild: build, source: .from(environment: env),
                           betaFolder: home.appending(path: "Library/Application Support/OmniNative/Beta"))
    }

    /// The newest beta when it is newer than this app, else nil.
    public func check() async throws -> BetaRelease? {
        try await exclusive {
            guard let candidate = try UpdateFeed.newest(releases: try await self.fetch(self.source.releases),
                                                        source: self.source),
                  candidate.build > self.installedBuild else { return nil }
            return try UpdateFeed.release(candidate, update: try await self.fetch(candidate.update))
        }
    }

    /// Downloads, verifies and unpacks the package, then asks its install.sh whether it can install now.
    /// Returns the package folder.
    public func prepare(_ release: BetaRelease) async throws -> URL {
        try await exclusive {
            let downloads = self.betaFolder.appending(path: "downloads")
            try? FileManager.default.removeItem(at: downloads)
            let folder = downloads.appending(path: String(release.build))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let zip = folder.appending(path: "package.zip")
            let temporary: URL
            let response: URLResponse
            do { (temporary, response) = try await self.session.download(for: self.get(release.archive)) }
            catch { throw UpdateError.network(error.localizedDescription) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.network("Tải gói thất bại.") }
            try FileManager.default.moveItem(at: temporary, to: zip)
            guard try Self.sha256(of: zip) == release.archiveSHA256 else {
                throw UpdateError.package("Checksum của gói tải về không khớp update.json.")
            }
            let unpacked = folder.appending(path: "package")
            let (status, _) = try await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
            guard status == 0 else { throw UpdateError.package("Không giải nén được gói.") }
            let package = try Self.packageFolder(in: unpacked, build: release.build)
            let (ready, output) = try await Self.run("/bin/bash", [package.appending(path: "install.sh").path, "--check"])
            guard ready == 0 else { throw UpdateError.installer(Self.lastLine(output)) }
            return package
        }
    }

    /// Starts install.sh to install once this app has quit. The caller then quits the app.
    public func handOver(_ package: URL, appProcess: Int32) throws {
        let log = betaFolder.appending(path: "update.log")
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: log)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [package.appending(path: "install.sh").path, "--after-app-exit", String(appProcess), "--open"]
        process.currentDirectoryURL = package
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
    }

    /// The message install.sh left after a failed update, removed once read.
    public func takeUpdateError() -> String? {
        let file = betaFolder.appending(path: "update-error")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: file)
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : String(message.prefix(600))
    }

    // MARK: - Helpers

    private func exclusive<T>(_ work: () async throws -> T) async throws -> T {
        guard !busy else { throw UpdateError.installer("Đang kiểm tra hoặc tải bản cập nhật.") }
        busy = true
        defer { busy = false }
        return try await work()
    }

    private func get(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("OmniBeta-Updater", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func fetch(_ url: URL) async throws -> Data {
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: get(url)) }
        catch { throw UpdateError.network(error.localizedDescription) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.network("GitHub trả về mã \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return data
    }

    nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The one folder in an unpacked zip that holds install.sh and a manifest for this build.
    nonisolated static func packageFolder(in unpacked: URL, build: Int) throws -> URL {
        let items = (try? FileManager.default.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)) ?? []
        let folders = items.filter { $0.hasDirectoryPath && !$0.lastPathComponent.hasPrefix(".") }
        guard folders.count == 1, let package = folders.first,
              FileManager.default.isExecutableFile(atPath: package.appending(path: "install.sh").path),
              let data = try? Data(contentsOf: package.appending(path: "manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["build"] as? Int == build
        else { throw UpdateError.package("Gói không có install.sh hoặc manifest đúng build \(build).") }
        return package
    }

    nonisolated static func lastLine(_ output: String) -> String {
        let line = output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let message = line.hasPrefix("install: ") ? String(line.dropFirst(9)) : line
        return message.isEmpty ? "install.sh từ chối cài." : String(message.prefix(400))
    }

    /// Runs a tool to completion and returns its status and combined output.
    nonisolated static func run(_ tool: String, _ arguments: [String]) async throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let output = Output()
        let reader = pipe.fileHandleForReading
        // Drain while it runs, so a chatty tool cannot fill the pipe and stall.
        reader.readabilityHandler = { handle in output.append(handle.availableData) }
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                reader.readabilityHandler = nil
                output.append(reader.readDataToEndOfFile())
                continuation.resume(returning: (process.terminationStatus, output.text))
            }
            do { try process.run() } catch {
                reader.readabilityHandler = nil
                continuation.resume(throwing: UpdateError.installer(error.localizedDescription))
            }
        }
    }
}

/// Output collected from a pipe on its reader's queue.
private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.withLock { data.append(chunk) }
    }

    var text: String {
        lock.withLock { String(decoding: data, as: UTF8.self) }
    }
}
