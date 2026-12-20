import AppKit
import Foundation

/// Opens a CLI's own sign-in command in Terminal. Omni writes a short `.command`
/// file and lets Terminal run it, so it needs no Automation permission and never
/// sees what the person types. The argv comes only from Core's fixed list.
enum SignInLauncher {
    /// Each word must be a plain lowercase command word, such as `auth` or `login`.
    static func script(_ argv: [String]) -> String? {
        guard !argv.isEmpty, argv.allSatisfy(isPlainWord) else { return nil }
        let command = argv.map { "'\($0)'" }.joined(separator: " ")
        return "#!/bin/zsh -l\n\(command)\necho; echo \"Xong thì quay lại Omni và bấm Kiểm tra lại.\"\n"
    }

    /// Writes the script with mode 0700 into `directory`; nil when the argv is refused.
    static func write(_ argv: [String], in directory: URL = FileManager.default.temporaryDirectory) throws -> URL? {
        guard let script = script(argv) else { return nil }
        let url = directory.appendingPathComponent("omni-sign-in-\(UUID().uuidString).command")
        try Data(script.utf8).write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    /// Writes the script and opens it with Terminal. Returns false when nothing was opened.
    @MainActor
    static func open(_ argv: [String]) -> Bool {
        guard let url = try? write(argv),
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
        else { return false }
        NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        return true
    }

    private static func isPlainWord(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || $0 == "-" }
    }
}
