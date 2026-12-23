import AppKit
import UserNotifications

/// Notification Center and the Dock.
@MainActor
final class SystemDesk: NSObject, RunCallDesk {
    private let center = UNUserNotificationCenter.current()
    private var activity: (any NSObjectProtocol)?

    /// Nil outside an app bundle, where Notification Center refuses to start.
    static func forThisApp() -> SystemDesk? {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil ? SystemDesk() : nil
    }

    override init() {
        super.init()
        center.delegate = self
    }

    func askPermission() {
        // Refusing is an answer too. The badge and the conversation still show what waits.
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func post(_ call: RunCall) {
        let content = UNMutableNotificationContent()
        content.title = call.kind.title
        content.subtitle = call.place
        content.body = call.body
        content.sound = .default
        content.threadIdentifier = call.project
        content.userInfo = ["run": call.run, "project": call.project]
        // One per run: a newer decision replaces the older notice.
        center.add(UNNotificationRequest(identifier: Self.id(call.run), content: content, trigger: nil))
    }

    func withdraw(run: Int64) {
        center.removeDeliveredNotifications(withIdentifiers: [Self.id(run)])
    }

    func showBadge(_ count: Int) {
        let label = count > 0 ? String(count) : nil
        if NSApplication.shared.dockTile.badgeLabel != label { NSApplication.shared.dockTile.badgeLabel = label }
    }

    func keepReading(_ isWorking: Bool) {
        if isWorking, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Theo dõi run đang chạy")
        } else if !isWorking, let running = activity {
            ProcessInfo.processInfo.endActivity(running)
            activity = nil
        }
    }

    private static func id(_ run: Int64) -> String { "run-\(run)" }
}

extension SystemDesk: UNUserNotificationCenterDelegate {
    /// Omni posts only for a run that is not in view, so it shows even while another Omni window is active.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let run = info["run"] as? Int64, let project = info["project"] as? String else { return }
        await MainActor.run {
            NSApplication.shared.activate()
            RunCallCenter.shared.show(run: run, project: project)
        }
    }
}
