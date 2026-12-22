import AppKit
import SwiftUI

/// Puts keyboard focus in the AI Lead field of the front window.
public struct FocusLeadAction {
    let action: () -> Void
    func callAsFunction() { action() }
}

/// A window action reachable from the menu bar.
public struct WindowAction {
    let action: () -> Void
    func callAsFunction() { action() }
}

/// Lets the first-launch page take a folder in place, instead of a second window.
public struct AdoptProjectAction {
    let action: (URL) -> Void
    func callAsFunction(_ url: URL) { action(url) }
}

extension FocusedValues {
    @Entry var adoptProject: AdoptProjectAction?
    @Entry var focusLead: FocusLeadAction?
    @Entry var showPalette: WindowAction?
    @Entry var newRun: WindowAction?
    @Entry var newChat: WindowAction?
}

/// Run menu commands. Primary actions use ⌘↩ on the inspector's one prominent button.
public struct RunCommands: Commands {
    @FocusedValue(\.focusLead) private var focusLead
    @FocusedValue(\.showPalette) private var showPalette
    @FocusedValue(\.newRun) private var newRun

    public init() {}

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            NewChatCommand()
            Button("Run mới…") { newRun?() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(newRun == nil)
            OpenProjectCommand()
        }
        CommandMenu("Run") {
            Button("Bảng lệnh") { showPalette?() }
                .keyboardShortcut("k")
                .disabled(showPalette == nil)
            Button("Nhắn AI Lead") { focusLead?() }
                .keyboardShortcut("l")
                .disabled(focusLead == nil)
        }
    }
}

/// Window group ID for real Rust Core windows, one per opened project folder.
public enum ProjectWindow {
    public static let id = "project"
    /// The window the app launches with.
    public static let mainID = "main"

    /// Choose a project folder. The canonical path is resolved when a run is submitted.
    @MainActor
    public static func choose(_ open: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Mở"
        panel.message = "Chọn thư mục dự án. Không có gì chạy cho đến khi bạn gửi tin hoặc giao việc."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            open(url)
        }
    }
}

/// ⌘N starts a conversation in the front window, or brings a window back when none is open.
struct NewChatCommand: View {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.newChat) private var newChat

    var body: some View {
        Button(newChat == nil ? "Cửa sổ mới" : "Cuộc trò chuyện mới") {
            if let newChat { newChat() } else { openWindow(id: ProjectWindow.mainID) }
        }
        .keyboardShortcut("n")
    }
}

/// File > Mở dự án… opens a real Rust Core window, separate from the sample preview.
struct OpenProjectCommand: View {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.adoptProject) private var adoptProject

    var body: some View {
        Button("Mở dự án…") {
            ProjectWindow.choose { url in
                if let adoptProject { adoptProject(url) } else { openWindow(id: ProjectWindow.id, value: url) }
            }
        }
        .keyboardShortcut("o")
    }
}
