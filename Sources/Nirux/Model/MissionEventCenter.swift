import Foundation

/// Watches and drains the explicit mission-event queue using the same
/// rename-aside JSONL pattern as AgentHookCenter.
@MainActor
final class MissionEventCenter {
    static let shared = MissionEventCenter(store: .shared)

    nonisolated static var defaultEventsURL: URL {
        Persistence.stateDirectory.appendingPathComponent("mission-events.jsonl")
    }

    private let store: MissionStore
    private let eventsURL: URL
    private let isEnabled: () -> Bool
    private let initialRetryDelay: TimeInterval
    private let maximumRetryDelay: TimeInterval
    /// Return true once the app acted on the event (see
    /// `MissionEvent.deliveredAt`); false retries it on the next drain.
    var onEvent: ((Mission, MissionEvent) -> Bool)?

    private var nextRetryDelay: TimeInterval
    private let queue = QueueFile.Reader(name: "MissionEvents")
    private lazy var watcher = QueueWatcher(url: eventsURL, name: queue.name) { [weak self] in self?.drain() }

    init(
        store: MissionStore,
        eventsURL: URL = MissionEventCenter.defaultEventsURL,
        initialRetryDelay: TimeInterval = 0.5,
        maximumRetryDelay: TimeInterval = 30,
        isEnabled: @escaping () -> Bool = {
            PersistedSettings.effective(Persistence.load()?.settings).missionHandoffsEnabled
        }
    ) {
        let retryDelay = max(0.01, initialRetryDelay)
        self.store = store
        self.eventsURL = eventsURL
        self.isEnabled = isEnabled
        self.initialRetryDelay = retryDelay
        self.maximumRetryDelay = max(retryDelay, maximumRetryDelay)
        nextRetryDelay = retryDelay
    }

    func start() {
        watcher.start()
    }

    private func scheduleRetry() {
        let delay = nextRetryDelay
        nextRetryDelay = min(maximumRetryDelay, nextRetryDelay * 2)
        watcher.schedule(after: delay)
    }

    private func resetRetryDelay() {
        nextRetryDelay = initialRetryDelay
    }

    /// False when a writer held the queue: what it holds isn't applied yet,
    /// and what to type mustn't be decided on it.
    @discardableResult
    func drain() -> Bool {
        watcher.cancelScheduled()
        guard store.ensureLoaded() else {
            scheduleRetry()
            return true
        }
        switch queue.drain(eventsURL, read: { process($0) }) {
        case .done:
            resetRetryDelay()
            deliverPendingEvents()
            return true
        case .kept:
            scheduleRetry()
            return true
        case .busy:
            watcher.schedule()
            return false
        }
    }

    private func process(_ source: URL) -> Bool {
        guard let data = try? Data(contentsOf: source) else { return false }
        let decoder = JSONDecoder()
        var persistenceFailed = false
        for line in data.split(separator: 0x0A) {
            guard let incoming = try? decoder.decode(MissionEvent.self, from: Data(line)) else {
                continue
            }
            switch store.process(incoming, enabled: isEnabled()) {
            case .rejected:
                continue
            case .persistenceFailed:
                persistenceFailed = true
            case let .accepted(accepted):
                if let accepted { deliver(accepted) }
            }
        }
        guard !persistenceFailed else { return false }
        do {
            try FileManager.default.removeItem(at: source)
            return true
        } catch {
            return false
        }
    }

    func deliverPendingEvents() {
        guard store.ensureLoaded() else { return }
        let enabled = isEnabled()
        for pending in store.pendingEvents() where pending.mission.isCarried(handoffsEnabled: enabled) {
            deliver(pending)
        }
    }

    private func deliver(_ accepted: MissionStore.AcceptedEvent) {
        guard onEvent?(accepted.mission, accepted.event) == true else { return }
        store.markDelivered(eventID: accepted.event.id)
    }

    func stop() {
        watcher.stop()
        resetRetryDelay()
    }
}
