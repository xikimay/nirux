import Foundation
import NiruxCore
import Observation

/// One task's journal, read on as the server writes it.
@MainActor @Observable
final class LiveTask {
    let id: String
    let screen = ThreadScreen()
    private(set) var journal: [NiruxCloud.Entry]
    private(set) var moments: [NiruxCloud.Moment]
    private(set) var digest: NiruxCloud.Digest
    private(set) var history: ThreadHistory
    /// What keeps the server away, while it tries again.
    private(set) var trouble: String?

    init(id: String, journal: [NiruxCloud.Entry]) {
        self.id = id
        self.journal = journal
        moments = NiruxCloud.Moment.timeline(journal)
        digest = NiruxCloud.Digest(journal)
        history = ThreadHistory(journal)
    }

    /// The status the journal says last.
    var status: NiruxCloud.Status? { Self.status(in: journal) }

    static func status(in journal: [NiruxCloud.Entry]) -> NiruxCloud.Status? {
        journal.lazy.reversed().compactMap { entry -> NiruxCloud.Status? in
            if case .status(let status) = entry.data { NiruxCloud.Status(rawValue: status) } else { nil }
        }.first
    }

    /// The entry that last said the agent works: each one can be a new turn.
    var workSequence: Int? {
        let last = journal.last { if case .status = $0.data { true } else { false } }
        return last?.data == .status(NiruxCloud.Status.working.rawValue) ? last?.seq : nil
    }

    /// The entry that last asked for the session elsewhere, or gave up moving it: its row changed with it.
    var moveSequence: Int? {
        journal.last { entry in
            switch entry.data {
            case .unread("owner.requested"), .handBackFailed: true
            default: false
            }
        }?.seq
    }

    func hasTerminalDialog(in list: TaskList) -> Bool {
        // Why: a journal the phone can't read may still show a dialog answered since.
        guard trouble == nil, let task = list.tasks.first(where: { $0.id == id }) else { return false }
        return digest.hasTerminalDialog(agent: task.agent, owner: task.owner, status: status ?? TaskList.status(task))
    }

    /// Follows the journal until cancelled: reads what it missed in one go,
    /// then the stream. A stream that falls silent opens again at once, one
    /// that ends after a second (a hop may end idle streams before the
    /// server does), and one that fails without handing anything after a
    /// growing pause.
    func follow(through list: TaskList, activation: UUID?) async {
        guard let activation else { return }
        let visit = list.visits[id]
        var pause = Duration.zero
        while !Task.isCancelled, list.notes.isActive(activation) {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled, list.notes.isActive(activation) else { return }
            let before = journal.last?.seq ?? 0
            do {
                let entries = try await list.readJournal(id, after: before, activation: activation, visit: visit)
                guard !Task.isCancelled, list.notes.isActive(activation) else { return }
                take(entries)
                trouble = nil
                if visit != nil {
                    pause = .seconds(2)
                    continue
                }
                let start = journal.last?.seq ?? 0
                do {
                    try await list.link.call { [id] client in
                        try await client.follow(id, after: start) { entry in
                            await MainActor.run {
                                if !Task.isCancelled, list.notes.isActive(activation) { self.take([entry]) }
                            }
                        }
                    }
                } catch let silence as URLError where silence.code == .timedOut {
                    pause = .zero
                    continue
                }
                pause = .seconds(1)
            } catch {
                guard !Task.isCancelled, list.notes.isActive(activation) else { return }
                if let visit, !list.isTakingPhoto || list.visits[id] != visit {
                    if list.visits[id] == visit {
                        list.withdrawLead(id)
                        trouble = list.reading(error)
                    }
                    return
                }
                trouble = list.reading(error)
                pause = (journal.last?.seq ?? 0) > before ? .seconds(1) : min(max(pause * 2, .seconds(1)), .seconds(30))
            }
        }
    }

    func take(_ entries: [NiruxCloud.Entry]) {
        let new = entries.drop { $0.seq <= journal.last?.seq ?? 0 }
        guard !new.isEmpty else { return }
        journal += new
        screen.applied(to: self, appended: new)
        moments = NiruxCloud.Moment.timeline(journal)
        digest = NiruxCloud.Digest(journal)
        history = ThreadHistory(journal)
        trouble = nil
    }
}
