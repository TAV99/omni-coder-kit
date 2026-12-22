import Foundation

/// The last accepted New Run choices of one project, so the next run needs only a goal.
/// Kept in the app. File grants stay with the preset, and per-run options are asked each time.
public struct RunDefaults: Codable, Equatable, Sendable {
    public let preset: String
    public let mode: DesktopMode
    public let test: String

    public init(preset: String, mode: DesktopMode, test: String) {
        self.preset = preset
        self.mode = mode
        self.test = test
    }

    /// Nil for a repeated run: its team is a snapshot, not a preset to offer again.
    /// A mode without a test keeps the test file already known for the project.
    public init?(accepted draft: RunDraft, previous: RunDefaults?) {
        guard !draft.preset.isEmpty else { return nil }
        let test = draft.test.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(preset: draft.preset, mode: draft.mode, test: test.isEmpty ? previous?.test ?? "" : test)
    }

    public func draft(preset: String, team: [CoreIPC.Agent]) -> RunDraft {
        RunDraft(preset: preset, team: team, mode: mode, test: test)
    }

    static func key(_ project: String) -> String { "omni.native.newRun." + project }

    public static func load(project: String, from store: UserDefaults = .standard) -> RunDefaults? {
        (store.object(forKey: key(project)) as? Data).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    public func save(project: String, in store: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        store.set(data, forKey: Self.key(project))
    }
}
