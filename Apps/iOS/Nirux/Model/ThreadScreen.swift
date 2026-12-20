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
        if let stop = stops[row.id], stop.offer.turn == turn,
           [.stopped, .returned, .resumed, .refused(.turnOver)].contains(stop.state) { return nil }
        return .init(pairing: link.pairingID, activation: activation, space: row.space?.id, task: row.id, visit: visit, opaque: opaque, turn: turn)
    }
}

@MainActor @Observable
final class ThreadScreen {
    private var scope: ScreenFeed.Scope?
    private var frame: LiveScreenPreview?
    @ObservationIgnored private var generation: UUID?
    @ObservationIgnored private var reader: Task<Void, Never>?

    deinit { reader?.cancel() }

    func preview(for current: ScreenFeed.Scope?, journal: [NiruxCloud.Entry]) -> String? {
        guard let current, scope == current, let frame, frame.matches(turn: current.turn, journal: journal) else { return nil }
        return frame.text
    }

    func stop() {
        generation = nil
        reader?.cancel()
        reader = nil
        scope = nil
        frame = nil
    }

    func watch(_ next: ScreenFeed.Scope?, task: NiruxCloud.TaskSummary, list: TaskList) {
        stop()
        guard let next, let feed = list.screenFeed,
              list.screenScope(for: task, visit: next.visit) == next else { return }
        scope = next
        let token = UUID()
        generation = token
        reader = Task { [weak self, weak list] in
            guard self?.generation == token else { return }
            defer { if self?.generation == token { self?.stop() } }
            guard let list, let row = list.readableTask(task, visit: next.visit),
                  list.screenScope(for: row, visit: next.visit) == next else { return }
            await feed.watch(list, row) { [weak self, weak list] preview in
                guard let self, generation == token else { return }
                guard list?.screenScope(for: task, visit: next.visit) == next else { return stop() }
                guard let preview, preview.turn == next.turn, !preview.text.allSatisfy(\.isWhitespace) else {
                    frame = nil
                    return
                }
                frame = preview
            }
        }
    }

    func applied(_ journal: [NiruxCloud.Entry], appended: ArraySlice<NiruxCloud.Entry>) {
        guard scope != nil else { return }
        // A single journal page can both end this turn and start the next.
        if appended.contains(where: { $0.data == .status("idle") || $0.data == .status("stopped") }) {
            return stop()
        }
        guard let frame else { return }
        // A frame ahead of the journal stays hidden until its exact boundary arrives.
        if let boundary = LiveScreenPreview.boundary(in: journal), boundary <= frame.after { return }
        self.frame = nil
    }
}
