import NiruxCore
import UserNotifications

/// Shows what a ring is about: the server sends only that a task needs its
/// user, and this reads the task and its wait with the phone's own key. A
/// ring it can't read stays as it came, without buttons.
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    /// The rings this instance was given: iOS may give one several.
    private var rings: [Ring] = []

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let ring = Ring(deliver: contentHandler, shown: request.content)
        lock.withLock { rings.append(ring) }
        let payload = request.content.userInfo
        let opened = NiruxCloud.ringingOpened(payload)
        guard let task = NiruxCloud.ringingTask(payload), let wait = NiruxCloud.ringingWait(payload),
              let saved = try? PhoneStore().load()
        else { return ring.hand(nil) }
        let link = PhoneLink(saved.phone, key: saved.key)
        Task {
            async let summary = try? link.call { try await $0.tasks() }.first { $0.id == task }
            async let journal = try? link.call { try await $0.journal(of: task, ringOpenedAt: opened) }
            ring.hand(await NiruxCloud.ringing(of: wait, in: summary, journal: journal ?? []))
        }
    }

    override func serviceExtensionTimeWillExpire() {
        for ring in lock.withLock({ rings }) { ring.hand(nil) }
    }
}

/// A ring as it came, until it's handed to iOS: once, by the read or by
/// the time running out.
private final class Ring: @unchecked Sendable {
    private let lock = NSLock()
    private var deliver: ((UNNotificationContent) -> Void)?
    private let shown: UNNotificationContent

    init(deliver: @escaping (UNNotificationContent) -> Void, shown: UNNotificationContent) {
        (self.deliver, self.shown) = (deliver, shown)
    }

    /// Hands iOS the ring, written as `ringing` says, or as it came.
    func hand(_ ringing: NiruxCloud.Ringing?) {
        guard let deliver = lock.withLock({ defer { self.deliver = nil }; return self.deliver }) else { return }
        guard let ringing, let content = shown.mutableCopy() as? UNMutableNotificationContent else { return deliver(shown) }
        content.title = ringing.title
        content.body = ringing.body
        content.categoryIdentifier = ringing.answers.rawValue
        deliver(content)
    }
}
