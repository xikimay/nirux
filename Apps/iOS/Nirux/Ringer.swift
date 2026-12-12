import NiruxCore
import SwiftUI
import UserNotifications

/// Rings this iPhone when a task needs its user: gives the server the APNs
/// token, and opens the task of a notification tapped.
@MainActor @Observable
final class Ringer: NSObject, UIApplicationDelegate, @MainActor UNUserNotificationCenterDelegate {
    /// The APNs token, once iOS hands one.
    private(set) var token: Data?
    /// The task of the notification tapped last, until it shows.
    var opened: String?
    /// The token a paired phone's server took last: offered again only
    /// once it changes.
    private var taken: (device: String, token: Data)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        token = deviceToken
    }

    /// Gives `link`'s server the APNs token, then asks the user to allow
    /// notifications: only once the server rings phones. Whether that is
    /// settled: false when the token should be offered again.
    func offer(to link: PhoneLink) async -> Bool {
        let device = link.phone.device
        guard let token, taken.map({ $0 != (device, token) }) ?? true else { return true }
        do {
            try await link.call { try await $0.ringHere(device, token: token, sandbox: Self.sandbox) }
        } catch let refusal as NiruxCloudClient.Failure
                    where refusal == .answered(status: 409, reason: "this server does not ring phones") || refusal.saysThePhoneIsGone {
            return true
        } catch {
            return false
        }
        guard token == self.token else { return false }
        taken = (device, token)
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        opened = NiruxCloud.ringingTask(response.notification.request.content.userInfo)
    }

    /// Whether APNs reaches this build through Apple's sandbox: one Xcode
    /// signed for development. TestFlight and the App Store strip the profile.
    private static var sandbox: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let profile = try? Data(contentsOf: url),
              let start = profile.range(of: Data("<plist".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: profile[start.lowerBound..<end.upperBound], format: nil),
              let entitlements = (plist as? [String: Any])?["Entitlements"] as? [String: Any]
        else { return false }
        return entitlements["aps-environment"] as? String == "development"
        #endif
    }
}
