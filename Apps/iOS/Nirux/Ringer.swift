import NiruxCore
import SwiftUI
import UserNotifications

/// Rings this iPhone when a task needs its user: gives the server the APNs
/// token, answers from a ring's notification, and opens the task of one tapped.
@MainActor @Observable
final class Ringer: NSObject, UIApplicationDelegate, @MainActor UNUserNotificationCenterDelegate {
    let phone = Phone.onDevice()
    /// The APNs token, once iOS hands one.
    private(set) var token: Data?
    /// A task a ring opens, and the wait whose sheet it opens over it.
    struct Opened: Equatable {
        let task: String
        let review: String?
        var opened: Int?
    }

    struct Tap: Equatable {
        let ring: PhoneRing
        let review: Bool
    }

    var tapped: Tap?
    private var presented: [PhoneRing] = []
    private var taken: [String: Data] = [:]
    private var serverSilent: [String: String] = [:]
    private var unregistered: String?
    private var alertsOff = false

    func silence(for id: String) -> String? {
        unregistered ?? serverSilent[id] ?? (alertsOff ? String(localized: "Enable alerts in Settings › Notifications › Nirux.") : nil)
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(Self.categories)
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        token = deviceToken
        unregistered = nil
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        unregistered = String(localized: "Couldn’t register for notifications. \(error.localizedDescription)")
    }

    func register(_ list: TaskList) async {
        var pause = Duration.seconds(5)
        while !Task.isCancelled, !(await offer(to: list)) {
            try? await Task.sleep(for: pause)
            pause = min(pause * 2, .seconds(300))
        }
    }

    private func offer(to list: TaskList) async -> Bool {
        let link = list.link
        let id = link.pairingID
        let device = link.phone.device
        alertsOff = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
        guard let token else {
            // Why: iOS failed to give one (offline at launch): asked again on each pass until it does.
            if unregistered != nil { UIApplication.shared.registerForRemoteNotifications() }
            return false
        }
        guard !Task.isCancelled, taken[id] != token else { return true }
        do {
            try await link.call { try await $0.ringHere(device, token: token, sandbox: Self.sandbox) }
        } catch NiruxCloudClient.Failure.answered(409, "this server does not ring phones") {
            serverSilent[id] = String(localized: "\(NiruxCloud.name(link.phone.server)) doesn’t ring phones: its APNs key isn’t set (nirux-cloud’s deploy/README.md).")
            return true
        } catch NiruxCloudClient.Failure.answered(403, "a phone may not do this") {
            // Why: a server older than ringing (nirux-cloud #30) keeps this route to its owner.
            serverSilent[id] = String(localized: "\(NiruxCloud.name(link.phone.server)) doesn’t ring phones yet: update its nirux-cloud.")
            return true
        } catch let refusal as NiruxCloudClient.Failure where refusal.saysThePhoneIsGone {
            _ = list.reading(refusal)
            return true
        } catch {
            // Why: offered again either way; a failure that won't pass on its own is said meanwhile.
            if !Task.isCancelled, !((error as? NiruxCloudClient.Failure)?.isPassing ?? (error is URLError)) {
                serverSilent[id] = String(localized: "This iPhone may not ring: \(NiruxCloud.phoneDiagnosis(of: error, server: link.phone.server))")
            }
            return false
        }
        guard !Task.isCancelled, token == self.token else { return false }
        taken[id] = token
        serverSilent[id] = nil
        alertsOff = !((try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false)
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let normal: UNNotificationPresentationOptions = [.banner, .list, .sound]
        guard notification.request.trigger is UNPushNotificationTrigger else { return normal }
        guard notification.request.content.interruptionLevel != .passive else { return [] }
        let store = PhoneStore()
        guard let ring = phone.pairings.ring(notification.request.content.userInfo),
              let list = phone.list(for: ring) else { return [] }
        guard ring.wait != nil else { return normal }
        do {
            let preview = try await list.link.preview(ring, hidden: { store.hides($0, for: ring) }, current: { store.contains(ring) })
            guard preview != nil, phone.list(for: ring) === list else { return [] }
        } catch {
            // The server may be unreachable while a real permission waits.
            guard store.contains(ring) else { return [] }
        }
        guard !presented.contains(ring) else { return [] }
        presented = Array(presented.suffix(63)) + [ring]
        return normal
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let payload = response.notification.request.content.userInfo
        if case .unread = phone.stage { phone.reread() }
        guard let ring = phone.pairings.ring(payload) else { return }
        switch (response.actionIdentifier, ring.wait) {
        case (Action.allow, let wait?): await answer(.permission(wait: wait, allow: true), ring: ring)
        case (Action.deny, let wait?): await answer(.permission(wait: wait, allow: false), ring: ring)
        case (Action.reply, let wait?):
            guard let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return }
            await answer(.message(text, answers: wait), ring: ring)
        case (Action.review, .some): tapped = Tap(ring: ring, review: true)
        case (UNNotificationDefaultActionIdentifier, _): tapped = Tap(ring: ring, review: false)
        default: break
        }
    }

    private func answer(_ command: NiruxCloud.Command, ring: PhoneRing) async {
        let awake = Awake { Self.note(String(localized: "Answer unconfirmed. Check the task."), for: command, ring: ring) }
        defer { awake.end() }
        let store = PhoneStore()
        guard let list = phone.list(for: ring) else { return }
        let said: String
        do {
            let result = try await list.link.answer(
                command, ring: ring, hidden: { store.hides($0, for: ring) }, current: { store.contains(ring) }
            )
            switch result {
            case .sent: return
            case .answeredBefore(let earlier): said = String(localized: "Previous answer was \(earlier).")
            case .closed: said = String(localized: "Request unavailable. Check the thread.")
            case .needsOwner: said = String(localized: "Open the task and verify your identity to approve a push or merge.")
            }
        } catch {
            said = String(localized: "Nirux couldn’t answer: \(list.reading(error))")
        }
        guard phone.list(for: ring) === list else { return }
        if let note = Self.note(said, for: command, ring: ring) {
            try? await UNUserNotificationCenter.current().add(note)
        }
    }

    private static func note(_ said: String, for command: NiruxCloud.Command, ring: PhoneRing) -> UNNotificationRequest? {
        guard let pairs = try? PhoneStore().load(), let item = pairs.destination(for: ring) else { return nil }
        let note = UNMutableNotificationContent()
        if pairs.saved.count > 1 { note.title = pairs.label(for: item) }
        // A reply typed in a notification is kept nowhere else.
        note.body = if case .message(let text, _, _) = command { String(localized: "\(said)\nYour reply: “\(text)”") } else { said }
        note.userInfo = ring.payload
        note.threadIdentifier = ring.thread
        return UNNotificationRequest(identifier: "answer \(ring.thread) \(ring.wait ?? "")", content: note, trigger: nil)
    }

    private enum Action {
        static let allow = "nirux.allow"
        static let deny = "nirux.deny"
        static let review = "nirux.review"
        static let reply = "nirux.reply"
    }

    /// A ring's buttons, by the answers its wait takes.
    private static let categories: Set<UNNotificationCategory> = {
        let allow = UNNotificationAction(identifier: Action.allow, title: String(localized: "Allow"), options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: Action.deny, title: String(localized: "Deny"), options: [.authenticationRequired, .destructive])
        let review = UNNotificationAction(identifier: Action.review, title: String(localized: "Review…"), options: [.foreground])
        let reply = UNTextInputNotificationAction(
            identifier: Action.reply, title: String(localized: "Reply"), options: [.authenticationRequired], textInputButtonTitle: String(localized: "Send"), textInputPlaceholder: String(localized: "Your answer")
        )
        return Set(NiruxCloud.Ringing.Answers.allCases.map { answers in
            let actions = switch answers {
            case .allowOrDeny: [allow, deny]
            case .review: [review, deny]
            case .reply: [reply]
            }
            // Why: a locked phone that hides previews says only what APNs carried, not the agent's command.
            return UNNotificationCategory(
                identifier: answers.rawValue, actions: actions, intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: String(localized: "A task needs you")
            )
        })
    }()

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

/// The app kept awake out of sight until `end()`, as long as iOS allows:
/// `expired`'s notification says when iOS took the time back first.
@MainActor private final class Awake {
    private var lease = UIBackgroundTaskIdentifier.invalid

    init(expired: @escaping @MainActor @Sendable () -> UNNotificationRequest?) {
        lease = UIApplication.shared.beginBackgroundTask(withName: "Answer a ring") { [weak self] in
            if let note = expired() { UNUserNotificationCenter.current().add(note, withCompletionHandler: nil) }
            self?.end()
        }
    }

    func end() {
        guard lease != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lease)
        lease = .invalid
    }
}
