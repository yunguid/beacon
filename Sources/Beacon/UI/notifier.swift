import AppKit
import UserNotifications

/// Hands alerts to macOS. The rules are in `AlertPolicy`. Use it on the main thread.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// The user clicked an alert.
    var onClick: (() -> Void)?
    /// `permission` has a new value.
    var onPermissionChange: (() -> Void)? {
        didSet {
            if onPermissionChange != nil, permission != .unknown { onPermissionChange?() }
        }
    }

    private(set) var permission = AlertPermission.unknown {
        didSet {
            guard permission != oldValue else { return }
            DiagLog.shared.info("alert", "notification permission: \(permission)")
            onPermissionChange?()
        }
    }

    /// nil without an app bundle, as in the command line mode and in tests. Then nothing is sent.
    private let center: UNUserNotificationCenter?

    /// Create it in `applicationDidFinishLaunching` and keep it. macOS holds its delegate weakly,
    /// and a delegate that is set later misses the click that started the app.
    override init() {
        center = AlertDelivery.isPossible(bundle: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier)
            ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
    }

    /// The user can change the permission in System Settings at any time, and macOS does not say so.
    func refreshPermission() {
        center?.getNotificationSettings { [weak self] settings in   // on a background queue
            let permission: AlertPermission
            switch settings.authorizationStatus {
            case .notDetermined: permission = .notAsked
            case .denied: permission = .blocked
            default: permission = .allowed
            }
            DispatchQueue.main.async { [weak self] in self?.permission = permission }
        }
    }

    /// macOS shows its question once and remembers the answer. Later calls show nothing.
    func requestPermission() {
        center?.requestAuthorization(options: [.alert]) { [weak self] _, error in
            // `permission` does not say why. A user who said no may end up here too, so it is no warning.
            if let error { DiagLog.shared.info("alert", "notification permission not given: \(error.localizedDescription)") }
            DispatchQueue.main.async { [weak self] in self?.refreshPermission() }
        }
    }

    func send(_ alert: BeaconAlert) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        if alert.playsSound { content.sound = .default }
        let kind = alert.kind
        DiagLog.shared.info("alert", "\(kind): \(alert.body)")
        // Without a trigger macOS shows it at once.
        center.add(UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil)) { error in
            // Expected while the user blocks notifications, so this is no warning.
            if let error { DiagLog.shared.info("alert", "\(kind) not shown: \(error.localizedDescription)") }
        }
    }

    func openSystemSettings() {
        guard let identifier = Bundle.main.bundleIdentifier, let page = AlertDelivery.settingsPage(for: identifier) else { return }
        NSWorkspace.shared.open(page)
    }

    // MARK: UNUserNotificationCenterDelegate

    // macOS calls these on a queue of its own. Their Objective-C names are written out because the
    // methods are optional: with another name they would never be called, and nothing would say so.

    static func presentationOptions(hasSound: Bool) -> UNNotificationPresentationOptions {
        hasSound ? [.banner, .list, .sound] : [.banner, .list]
    }

    /// Without this macOS shows no alert while Beacon is the active app.
    @objc(userNotificationCenter:willPresentNotification:withCompletionHandler:)
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(Self.presentationOptions(hasSound: notification.request.content.sound != nil))
    }

    @objc(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            DispatchQueue.main.async { [weak self] in self?.onClick?() }
        }
        completionHandler()
    }
}
