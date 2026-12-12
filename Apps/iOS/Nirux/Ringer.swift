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
    /// Why this iPhone won't ring, when it won't.
    var silence: String? { unregistered ?? serverSilent?.why ?? (alertsOff ? "Notifications are off for Nirux: turn them on in Settings › Notifications › Nirux." : nil) }
    private var unregistered: String?
    /// Why the server of a pairing won't ring it.
    private var serverSilent: (device: String, why: String)?
    private var alertsOff = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        token = deviceToken
        unregistered = nil
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        unregistered = "iOS gave Nirux no address to ring this iPhone at: \(error.localizedDescription)"
    }

    /// Gives `link`'s server the APNs token, then asks the user to allow
    /// notifications: only once the server rings phones. Whether that is
    /// settled: false when the token should be offered again.
    func offer(to link: PhoneLink) async -> Bool {
        let device = link.phone.device
        if serverSilent?.device != device { serverSilent = nil }
        alertsOff = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
        guard let token else {
            // Why: iOS failed to give one (offline at launch): asked again on each pass until it does.
            if unregistered != nil { UIApplication.shared.registerForRemoteNotifications() }
            return false
        }
        guard taken.map({ $0 != (device, token) }) ?? true else { return true }
        do {
            try await link.call { try await $0.ringHere(device, token: token, sandbox: Self.sandbox) }
        } catch NiruxCloudClient.Failure.answered(409, "this server does not ring phones") {
            serverSilent = (device, "\(NiruxCloud.name(link.phone.server)) doesn’t ring phones: its APNs key isn’t set (nirux-cloud’s deploy/README.md).")
            return true
        } catch NiruxCloudClient.Failure.answered(403, "a phone may not do this") {
            // Why: a server older than ringing (nirux-cloud #30) keeps this route to its owner.
            serverSilent = (device, "\(NiruxCloud.name(link.phone.server)) doesn’t ring phones yet: update its nirux-cloud.")
            return true
        } catch let refusal as NiruxCloudClient.Failure where refusal.saysThePhoneIsGone {
            return true
        } catch {
            // Why: offered again either way; a failure that won't pass on its own is said meanwhile.
            if !Task.isCancelled, !((error as? NiruxCloudClient.Failure)?.isPassing ?? (error is URLError)) {
                serverSilent = (device, "This iPhone may not ring: \(NiruxCloud.phoneDiagnosis(of: error, server: link.phone.server))")
            }
            return false
        }
        guard token == self.token else { return false }
        (taken, serverSilent) = ((device, token), nil)
        alertsOff = !((try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false)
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
