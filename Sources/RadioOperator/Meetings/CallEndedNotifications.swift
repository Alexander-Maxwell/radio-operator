import Foundation
import UserNotifications

/// The "call seems over — stop recording?" ask for a MANUALLY started meeting
/// whose call app left the mic (auto-started meetings just stop). The
/// notification carries a Stop recording button; clicking the notification
/// itself does nothing beyond what macOS does (brings the app forward).
enum CallEndedNotifications {
    static let category = "radiooperator.callEnded"
    static let stopAction = "radiooperator.callEnded.stop"

    private static let delegate = Delegate()

    /// Register the category and the delegate that handles the button. Call
    /// once at launch. No other part of the app sets a notification delegate.
    static func register() {
        let center = UNUserNotificationCenter.current()
        let stop = UNNotificationAction(identifier: stopAction, title: "Stop recording", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: category, actions: [stop],
                                   intentIdentifiers: [], options: []),
        ])
        center.delegate = delegate
    }

    static func ask() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "Call ended?"
            content.body = "The call app let go of the mic and it's been quiet for a minute. Stop recording?"
            content.categoryIdentifier = category
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(_ center: UNUserNotificationCenter,
                                    didReceive response: UNNotificationResponse,
                                    withCompletionHandler completionHandler: @escaping () -> Void) {
            if response.actionIdentifier == CallEndedNotifications.stopAction {
                Task { @MainActor in
                    NSLog("RadioOperator auto-stop: user chose Stop recording from the call-ended notification")
                    MeetingController.shared.stop()
                }
            }
            completionHandler()
        }
    }
}
