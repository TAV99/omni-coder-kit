import AppKit
import OmniMock
import SwiftUI

/// DEBUG builds only: replay the mock from another starting point or at another speed.
struct DebugCommands: Commands {
    let session: MockSession

    var body: some Commands {
        CommandMenu("Debug") {
            Picker("Kịch bản", selection: Binding(get: { session.scenario }, set: { session.restart(scenario: $0) })) {
                ForEach(ScenarioName.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Tốc độ", selection: Binding(get: { session.speed }, set: { session.restart(speed: $0) })) {
                Text("1×").tag(PlaybackSpeed.normal)
                Text("10×").tag(PlaybackSpeed.fast)
                Text("Tức thì").tag(PlaybackSpeed.instant)
            }
            Menu("Giao diện") {
                Button("Theo hệ thống") { NSApp.appearance = nil }
                Button("Sáng") { NSApp.appearance = NSAppearance(named: .aqua) }
                Button("Tối") { NSApp.appearance = NSAppearance(named: .darkAqua) }
            }
            Menu("Cỡ cửa sổ") {
                Button("1440 × 900") { resize(1440, 900) }
                Button("1024 × 720") { resize(1024, 720) }
            }
            Button("Phát lại từ đầu") { session.restart() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        }
    }

    /// Sizes the main window to an artboard's size for side-by-side comparison.
    private func resize(_ width: CGFloat, _ height: CGFloat) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return }
        var frame = window.frame
        frame.origin.y += frame.height - height
        frame.size = CGSize(width: width, height: height)
        window.setFrame(frame, display: true)
    }
}
