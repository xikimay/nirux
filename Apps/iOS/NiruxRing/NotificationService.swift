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
        let store = PhoneStore()
        guard let route = try? store.load().ring(request.content.userInfo),
              route.wait != nil, let link = try? store.link(for: route) else { return ring.hand(nil) }
        Task {
            let preview: NiruxCloud.Ringing?
            do {
                preview = try await link.preview(route, hidden: { store.hides($0, for: route) }, current: { store.contains(route) })
            } catch {
                return ring.hand(nil)
            }
            guard let pairs = try? store.load(), let item = pairs.destination(for: route) else { return ring.hand(nil) }
            ring.hand(preview, passive: preview == nil, thread: route.thread, origin: pairs.saved.count > 1 ? pairs.label(for: item) : nil)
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

    func hand(_ ringing: NiruxCloud.Ringing?, passive: Bool = false, thread: String? = nil, origin: String? = nil) {
        guard let deliver = lock.withLock({ defer { self.deliver = nil }; return self.deliver }) else { return }
        guard let content = shown.mutableCopy() as? UNMutableNotificationContent else { return deliver(shown) }
        content.categoryIdentifier = ""
        content.threadIdentifier = thread ?? ""
        if passive {
            content.interruptionLevel = .passive
            content.sound = nil
            content.title = ""
            content.body = "Session updated"
        }
        guard let ringing else { return deliver(content) }
        content.title = origin.map { "\($0) · \(ringing.title)" } ?? ringing.title
        content.body = ringing.body
        content.categoryIdentifier = ringing.answers.rawValue
        deliver(content)
    }
}
