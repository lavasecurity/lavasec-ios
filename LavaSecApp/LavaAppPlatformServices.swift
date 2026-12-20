import Foundation
import LavaSecKit

/// The foreground app requests permission. The provider owns all connectivity delivery.
@MainActor
protocol ProtectionNotificationPresenting: AnyObject {
    func requestAuthorization() async -> Bool
}

/// The first app composition boundary for native presentation effects. Construction is
/// side-effect free: observation/authorization remains at the existing lifecycle sites.
/// A headless model can use the same factory without starting foreground effects.
///
/// This deliberately contains only migrated dependencies, not the mutable app hub.
/// See infra's mobile UI plan, slice 1B; feature and durable service ownership follow
/// separately so this extraction cannot change their transaction or initialization order.
@MainActor
struct LavaAppPlatformServices {
    let protectionNotifications: any ProtectionNotificationPresenting
    let ambientProtection: any AmbientProtectionPresenter

    static func live() -> Self {
        Self(
            protectionNotifications: ProtectionUserNotificationController(),
            ambientProtection: LavaLiveActivityController()
        )
    }
}
