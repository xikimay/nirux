import NiruxCore
import SwiftUI
import UserNotifications

/// Rings this iPhone when a task needs its user: gives the server the APNs
/// token, answers from a ring's notification, and opens the task of one tapped.
@MainActor @Observable
final class Ringer: NSObject, UIApplicationDelegate, @MainActor UNUserNotificationCenterDelegate {
    /// The APNs token, once iOS hands one.
    private(set) var token: Data?
    /// A task a ring opens, and the wait whose sheet it opens over it.
    struct Opened: Equatable {
        let task: String
        let review: String?
    }

    /// The ring tapped last, until its task shows.
    var opened: Opened?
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
        UNUserNotificationCenter.current().setNotificationCategories(Self.categories)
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
        let payload = response.notification.request.content.userInfo
        guard let task = NiruxCloud.ringingTask(payload) else { return }
        let wait = NiruxCloud.ringingWait(payload)
        switch (response.actionIdentifier, wait) {
        case (Action.allow, let wait?): await answer(.permission(wait: wait, allow: true), toRing: wait, openedAt: NiruxCloud.ringingOpened(payload), of: task)
        case (Action.deny, let wait?): await answer(.permission(wait: wait, allow: false), toRing: wait, openedAt: NiruxCloud.ringingOpened(payload), of: task)
        case (Action.reply, let wait?):
            guard let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else { return }
            await answer(.message(text, answers: wait), toRing: wait, openedAt: NiruxCloud.ringingOpened(payload), of: task)
        case (Action.review, _): opened = Opened(task: task, review: wait)
        default: opened = Opened(task: task, review: nil)
        }
    }

    /// Answers a ring from its notification, the app out of sight: a
    /// notification says so when the answer didn't go.
    private func answer(_ command: NiruxCloud.Command, toRing wait: String, openedAt opened: Int?, of task: String) async {
        let awake = Awake { Self.note("Nirux may not have answered: iOS stopped it first. Open the task to see.", for: command, task: task, wait: wait) }
        defer { awake.end() }
        let said: String?
        switch Result(catching: { try PhoneStore().load() }) {
        case .success(let saved?): said = await Self.said(answering: command, toRing: wait, openedAt: opened, of: task, through: PhoneLink(saved.phone, key: saved.key))
        case .success(nil): said = "Nirux couldn’t answer: this iPhone is no longer paired. Open Nirux to pair it again."
        case .failure(let error): said = "Nirux couldn’t answer: \(error.localizedDescription)"
        }
        guard let said else { return }
        try? await UNUserNotificationCenter.current().add(Self.note(said, for: command, task: task, wait: wait))
    }

    /// Why `command`, answering `task`'s `wait` through `link`, didn't go, if it didn't.
    private static func said(
        answering command: NiruxCloud.Command, toRing wait: String, openedAt opened: Int?, of task: String, through link: PhoneLink
    ) async -> String? {
        do {
            return switch try await link.answer(command, toRing: wait, openedAt: opened, of: task) {
            case .sent: nil
            case .answeredBefore(let earlier): "This wait already had your answer: \(earlier)."
            case .closed: "That wait already had an answer, or has closed."
            case .needsOwner: "Allowing a push or a merge takes Face ID: open the task to allow it."
            }
        } catch {
            return "Nirux couldn’t answer: \(NiruxCloud.phoneDiagnosis(of: error, server: link.phone.server))"
        }
    }

    /// A notification that says how `command`, an answer to `task`'s `wait`, went, and opens the task.
    private static func note(_ said: String, for command: NiruxCloud.Command, task: String, wait: String) -> UNNotificationRequest {
        let note = UNMutableNotificationContent()
        // Why: a reply typed in a notification is kept nowhere else.
        note.body = if case .message(let text, _, _) = command { "\(said)\nYour reply: “\(text)”" } else { said }
        note.userInfo = NiruxCloud.ringingPayload(task: task)
        return UNNotificationRequest(identifier: "answer \(task) \(wait)", content: note, trigger: nil)
    }

    private enum Action {
        static let allow = "nirux.allow"
        static let deny = "nirux.deny"
        static let review = "nirux.review"
        static let reply = "nirux.reply"
    }

    /// A ring's buttons, by the answers its wait takes.
    private static let categories: Set<UNNotificationCategory> = {
        let allow = UNNotificationAction(identifier: Action.allow, title: "Allow", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: Action.deny, title: "Deny", options: [.authenticationRequired, .destructive])
        let review = UNNotificationAction(identifier: Action.review, title: "Review…", options: [.foreground])
        let reply = UNTextInputNotificationAction(
            identifier: Action.reply, title: "Reply", options: [.authenticationRequired], textInputButtonTitle: "Send", textInputPlaceholder: "Your answer"
        )
        return Set(NiruxCloud.Ringing.Answers.allCases.map { answers in
            let actions = switch answers {
            case .allowOrDeny: [allow, deny]
            case .review: [review, deny]
            case .reply: [reply]
            }
            // Why: a locked phone that hides previews says only what APNs carried, not the agent's command.
            return UNNotificationCategory(
                identifier: answers.rawValue, actions: actions, intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: "A task needs you"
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

    init(expired: @escaping @MainActor @Sendable () -> UNNotificationRequest) {
        lease = UIApplication.shared.beginBackgroundTask(withName: "Answer a ring") { [weak self] in
            UNUserNotificationCenter.current().add(expired(), withCompletionHandler: nil)
            self?.end()
        }
    }

    func end() {
        guard lease != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lease)
        lease = .invalid
    }
}
