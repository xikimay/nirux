import Foundation
import NiruxCore
import Observation

/// The link delivers ordered replacements and sends nil on clear, expiry or disconnection.
struct ScreenFeed {
    struct Scope: Equatable {
        let pairing: String
        let activation: UUID
        let space: String?
        let task: String
        let visit: UUID
        let opaque: String
        let turn: UUID
    }

    typealias Receive = @MainActor @Sendable (LiveScreenPreview?) -> Void
    let id: @MainActor (TaskList, NiruxCloud.TaskSummary) -> String?
    let watch: @MainActor (TaskList, NiruxCloud.TaskSummary, @escaping Receive) async -> Void
}

extension TaskList {
    func screenScope(for task: NiruxCloud.TaskSummary, visit: UUID?) -> ScreenFeed.Scope? {
        guard let screenFeed, let activation = notes.activation, let visit,
              let row = readableTask(task, visit: visit), !row.requiresLeadAccess, row.owner == .mac, row.wanted == .mac,
              !unread.contains(row.id), digests[row.id] != nil, row.directMessagesV1?.mode == .send,
              Self.status(row) != .stopped, let turn = row.directInterruptV1?.turn,
              let opaque = screenFeed.id(self, row) else { return nil }
        if let stop = stops[row.id], stop.offer.turn == turn {
            let outcome = stop.outcome(in: ThreadHistory(journal(of: row)))
            if outcome.interrupted || outcome == .refused(.turnOver) { return nil }
        }
        return .init(pairing: link.pairingID, activation: activation, space: row.space?.id, task: row.id, visit: visit, opaque: opaque, turn: turn)
    }
}

@MainActor @Observable
final class ThreadScreen {
    // The view may still hold its previous scope when Stop is confirmed.
    @MainActor private final class Watch {
        let scope: ScreenFeed.Scope
        let task: NiruxCloud.TaskSummary
        weak var list: TaskList?

        init(_ scope: ScreenFeed.Scope, task: NiruxCloud.TaskSummary, list: TaskList) {
            self.scope = scope
            self.task = task
            self.list = list
        }

        var isCurrent: Bool { list?.screenScope(for: task, visit: scope.visit) == scope }
    }

    private var active: Watch?
    private var frame: LiveScreenPreview?
    @ObservationIgnored private var reader: Task<Void, Never>?

    deinit { reader?.cancel() }

    func preview(for current: ScreenFeed.Scope?, journal: [NiruxCloud.Entry]) -> String? {
        guard let current, let active, active.scope == current, let frame, active.isCurrent,
              frame.matches(turn: current.turn, journal: journal) else { return nil }
        return frame.text
    }

    func stop() {
        active = nil
        reader?.cancel()
        reader = nil
        frame = nil
    }

    func watch(_ next: ScreenFeed.Scope?, task: NiruxCloud.TaskSummary, list: TaskList) {
        stop()
        guard let next, let feed = list.screenFeed else { return }
        let watch = Watch(next, task: task, list: list)
        guard watch.isCurrent else { return }
        active = watch
        reader = Task { [weak self] in
            guard self?.active === watch else { return }
            defer { if self?.active === watch { self?.stop() } }
            guard watch.isCurrent, let list = watch.list, let row = list.readableTask(task, visit: next.visit) else { return }
            await feed.watch(list, row) { [weak self] preview in
                guard let self, active === watch else { return }
                guard watch.isCurrent else { return stop() }
                guard let preview, preview.turn == next.turn, !preview.text.allSatisfy(\.isWhitespace) else {
                    frame = nil
                    return
                }
                frame = preview
            }
        }
    }

    func applied(to live: LiveTask, appended: ArraySlice<NiruxCloud.Entry>) {
        guard let active else { return }
        // The row may already name the next turn before the journal ends the previous one.
        if appended.contains(where: { $0.data == .status("idle") || $0.data == .status("stopped") }) {
            guard live.status == .working, let list = active.list else { return stop() }
            return watch(active.scope, task: active.task, list: list)
        }
        guard let frame else { return }
        // A frame ahead of the journal stays hidden until its exact boundary arrives.
        if let boundary = LiveScreenPreview.boundary(in: live.journal), boundary <= frame.after { return }
        self.frame = nil
    }
}
