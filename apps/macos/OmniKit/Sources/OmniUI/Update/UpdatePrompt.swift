import AppKit

/// The beta's update dialogs. Checks quietly at launch and on demand from Omni › Kiểm tra cập nhật….
/// Nothing installs until the tester chooses Cập nhật và mở lại.
@MainActor
public enum UpdatePrompt {
    private static var launched = false

    /// Once per launch: report a failed update, then check quietly after the first window settles.
    public static func scheduleLaunchCheck(_ updater: BetaUpdater) {
        guard !launched else { return }
        launched = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if let message = updater.takeUpdateError() {
                alert("Bản cập nhật trước chưa cài xong", message + "\n\nOmni Beta vẫn ở bản đang dùng. Dữ liệu không bị thay đổi.")
            }
            await check(updater, quietly: true)
        }
    }

    /// Checks GitHub. Quiet checks show nothing unless a newer beta exists.
    public static func check(_ updater: BetaUpdater, quietly: Bool) async {
        do {
            guard let release = try await updater.check() else {
                if !quietly { alert("Bạn đang dùng bản mới nhất", "Omni Beta build \(updater.installedBuild).") }
                return
            }
            offer(release, updater)
        } catch {
            if !quietly { alert("Không kiểm tra được bản cập nhật", error.localizedDescription) }
        }
    }

    private static func offer(_ release: BetaRelease, _ updater: BetaUpdater) {
        let alert = NSAlert()
        alert.messageText = "Có bản Omni Beta mới"
        var info = "Bản \(release.version) (build \(release.build)). Bạn đang dùng build \(updater.installedBuild)."
        info += "\n\nOmni sẽ tải gói, kiểm checksum, đóng app, dừng Core khi không có run nào chạy, sao lưu dữ liệu, cài rồi mở lại."
        if !release.notes.isEmpty { info += "\n\n" + release.notes }
        alert.informativeText = info
        alert.addButton(withTitle: "Cập nhật và mở lại")
        alert.addButton(withTitle: "Để sau")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in await install(release, updater) }
    }

    private static func install(_ release: BetaRelease, _ updater: BetaUpdater) async {
        do {
            let package = try await updater.prepare(release)
            try updater.handOver(package, appProcess: ProcessInfo.processInfo.processIdentifier)
            NSApp.terminate(nil)
        } catch {
            alert("Chưa cập nhật được", error.localizedDescription + "\n\nOmni Beta vẫn ở bản đang dùng.")
        }
    }

    private static func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
