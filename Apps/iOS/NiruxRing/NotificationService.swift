import NiruxCore
import UserNotifications

/// Shows what a ring is about: the server sends only that a task needs its
/// user, and this reads the task and its wait with the phone's own key. A
/// ring it can't read stays as it came, without buttons.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    /// The ring as it came, until it's handed to iOS: once, by the read or
    /// by the time running out.
    private var held: (deliver: (UNNotificationContent) -> Void, shown: UNNotificationContent)?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock { held = (contentHandler, request.content) }
        let payload = request.content.userInfo
        let opened = NiruxCloud.ringingOpened(payload)
        guard let task = NiruxCloud.ringingTask(payload), let wait = NiruxCloud.ringingWait(payload),
              let saved = try? PhoneStore().load()
        else { return hand(nil) }
        let link = PhoneLink(saved.phone, key: saved.key)
        Task {
            async let summary = try? link.call { try await $0.tasks() }.first { $0.id == task }
            async let journal = try? link.call { try await $0.journal(of: task, ringOpenedAt: opened) }
            hand(await NiruxCloud.ringing(of: wait, in: summary, journal: journal ?? []))
        }
    }

    override func serviceExtensionTimeWillExpire() {
        hand(nil)
    }

    /// Hands iOS the ring, written as `ringing` says, or as it came.
    private func hand(_ ringing: NiruxCloud.Ringing?) {
        guard let (deliver, shown) = lock.withLock({ defer { held = nil }; return held }) else { return }
        guard let ringing, let content = shown.mutableCopy() as? UNMutableNotificationContent else { return deliver(shown) }
        content.title = ringing.title
        content.body = ringing.body
        content.categoryIdentifier = ringing.answers.rawValue
        deliver(content)
    }
}
