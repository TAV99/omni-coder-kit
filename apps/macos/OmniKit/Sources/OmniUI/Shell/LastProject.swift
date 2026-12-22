import Foundation

/// The project folder the app reopens at launch. Kept in the app only.
enum LastProject {
    private static let key = "omni.native.lastProject"

    static func save(_ path: String, in store: UserDefaults = .standard) {
        store.set(path, forKey: key)
    }

    /// Nil when nothing was opened yet or the folder is gone.
    static func load(from store: UserDefaults = .standard) -> URL? {
        guard let path = store.string(forKey: key), path.hasPrefix("/") else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        return URL(filePath: path, directoryHint: .isDirectory)
    }
}
