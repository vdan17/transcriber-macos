import AppKit
import Core
import UserNotifications

/// Handles the Dock icon (dropped files, "Open With"), quit confirmation and notifications.
@MainActor
public final class AppUIDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    public override init() { super.init() }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.setDelegate(self)
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        AppModel.open(urls)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let queue = AppModel.queue, queue.hasUnfinished else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = loc("Transcription in progress", "Идёт расшифровка")
        alert.informativeText = loc("If you quit now, unfinished jobs will be interrupted and will have to be started again.", "Если выйти сейчас, незаконченные задания прервутся и их придётся запускать заново.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: loc("Keep Working", "Продолжить работу"))
        alert.addButton(withTitle: loc("Quit", "Выйти"))
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    public func applicationWillTerminate(_ notification: Notification) {
        AppModel.queue?.shutdown()
    }

    // Show banners even while the app is in front.
    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification,
                                                   withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
