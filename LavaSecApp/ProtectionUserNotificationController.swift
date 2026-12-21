import Foundation
@preconcurrency import UserNotifications
import LavaSecKit

@MainActor
final class ProtectionUserNotificationController: ProtectionNotificationPresenting {
    private let notificationCenter: UNUserNotificationCenter
    init(notificationCenter: UNUserNotificationCenter = .current()) {
        self.notificationCenter = notificationCenter
    }

    func requestAuthorization() async -> Bool {
        await Self.canSendNotifications(using: notificationCenter)
    }

    private static func canSendNotifications(using notificationCenter: UNUserNotificationCenter) async -> Bool {
        let settings = await notificationCenter.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return true
        case .notDetermined: return (try? await notificationCenter.requestAuthorization(options: [.alert])) == true
        case .denied: return false
        @unknown default: return false
        }
    }
}
