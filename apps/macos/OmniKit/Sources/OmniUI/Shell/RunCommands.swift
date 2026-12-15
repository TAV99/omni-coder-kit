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

extension FocusedValues {
    @Entry var focusLead: FocusLeadAction?
    @Entry var showPalette: WindowAction?
    @Entry var newRun: WindowAction?
}

/// Run menu commands. Primary actions use ⌘↩ on the inspector's one prominent button.
public struct RunCommands: Commands {
    @FocusedValue(\.focusLead) private var focusLead
    @FocusedValue(\.showPalette) private var showPalette
    @FocusedValue(\.newRun) private var newRun

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .newItem) {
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

    /// Choose a project folder. The canonical path is resolved when a run is submitted.
    @MainActor
    public static func choose(_ open: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Mở"
        panel.message = "Chọn thư mục dự án. Omni kết nối Rust Core cục bộ; không có gì chạy cho đến khi bạn tạo run."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            open(url)
        }
    }
}

/// File > Mở dự án… opens a real Rust Core window, separate from the sample preview.
struct OpenProjectCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Mở dự án…") {
            ProjectWindow.choose { openWindow(id: ProjectWindow.id, value: $0) }
        }
        .keyboardShortcut("o")
    }
}
