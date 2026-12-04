import Foundation
import UserNotifications

protocol NotificationDelivering: AnyObject {
    var isAvailable: Bool { get }
    func requestAuthorization(completion: @escaping (Bool) -> Void)
    func deliver(_ event: CompletedTurnNotification)
}

/// System notification bridge backed by `UserNotifications`.
/// Strictly guards against accessing `UNUserNotificationCenter.current()` outside
/// a properly bundled `.app` (such as `swift test` / `xctest`) and never touches
/// the notification center during initialization or app startup.
final class SystemTurnNotifier: NotificationDelivering {
    struct FormattedContent: Equatable {
        let title: String
        let body: String
    }

    private final class ForegroundPresentationDelegate: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(_ center: UNUserNotificationCenter,
                                    willPresent notification: UNNotification,
                                    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            completionHandler([.banner, .sound])
        }
    }

    private let bundle: Bundle
    private var presentationDelegate: ForegroundPresentationDelegate?

    init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    static func canUseSystemNotifications(bundle: Bundle = .main) -> Bool {
        bundle.bundleURL.pathExtension == "app" && (bundle.bundleIdentifier?.isEmpty == false)
    }

    var isAvailable: Bool {
        Self.canUseSystemNotifications(bundle: bundle)
    }

    static func content(for event: CompletedTurnNotification) -> FormattedContent {
        let title = L10n.text("%@ finished", event.source.label)
        let durationText = TurnNotificationTracker.formatDuration(event.durationSeconds)
        let body: String
        if let speed = StatusDisplay.validSpeed(event.speed) {
            body = L10n.text("Completed in %@ · %@ tok/s", durationText, Fmt.tps(speed))
        } else {
            body = L10n.text("Completed in %@", durationText)
        }
        return FormattedContent(title: title, body: body)
    }

    func requestAuthorization(completion: @escaping (Bool) -> Void) {
        guard isAvailable, Self.canUseSystemNotifications(bundle: .main) else {
            DispatchQueue.main.async {
                completion(false)
            }
            return
        }

        let center = UNUserNotificationCenter.current()
        installDelegateIfNeeded(on: center)
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                DispatchQueue.main.async {
                    completion(true)
                }
            case .denied:
                DispatchQueue.main.async {
                    completion(false)
                }
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    DispatchQueue.main.async {
                        completion(granted)
                    }
                }
            @unknown default:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    DispatchQueue.main.async {
                        completion(granted)
                    }
                }
            }
        }
    }

    func deliver(_ event: CompletedTurnNotification) {
        guard isAvailable, Self.canUseSystemNotifications(bundle: .main) else { return }

        let center = UNUserNotificationCenter.current()
        installDelegateIfNeeded(on: center)
        let formatted = Self.content(for: event)
        let content = UNMutableNotificationContent()
        content.title = formatted.title
        content.body = formatted.body
        content.sound = .default

        let timestampMs = Int64((event.completedAt.timeIntervalSince1970 * 1000).rounded())
        let identifier = "tokspeed.turn.\(event.source.rawValue).\(timestampMs)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }

    private func installDelegateIfNeeded(on center: UNUserNotificationCenter) {
        if presentationDelegate == nil {
            let delegate = ForegroundPresentationDelegate()
            presentationDelegate = delegate
            if center.delegate == nil {
                center.delegate = delegate
            }
        }
    }
}
