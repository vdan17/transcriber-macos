import Foundation
import UserNotifications

/// Thin wrapper over UNUserNotificationCenter. Does nothing when the process is not a real .app bundle
/// (e.g. `swift run`), because the notification center would crash there.
@MainActor
enum Notifier {
    private static var isBundledApp: Bool { Bundle.main.bundleURL.pathExtension == "app" }
    private static var asked = false

    static func requestAuthorizationOnce() {
        guard isBundledApp, !asked else { return }
        asked = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        guard isBundledApp else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    static func setDelegate(_ delegate: UNUserNotificationCenterDelegate) {
        guard isBundledApp else { return }
        UNUserNotificationCenter.current().delegate = delegate
    }
}
