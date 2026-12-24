import Foundation
import NiruxCore

extension Notification.Name {
    static let cloudCopiesAvailabilityDidChange = Notification.Name("Nirux.cloudCopiesAvailabilityDidChange")
}

/// What the shell keeps between heartbeats for the copies it leaves on Nirux Cloud.
@MainActor
final class CloudCopies {
    /// When the copy of a turn's end goes again.
    struct Wait {
        let turn: TimeInterval
        let until: Date
        /// How often the network or the server failed.
        let outages: Int
        /// Something else failed once already.
        let hasFailed: Bool
    }

    /// Words for the user about a task's last copy, said once for each matter.
    struct Notice {
        let matter: String
        let words: String
    }

    /// Settings › Nirux Cloud, "Leave a copy of each session on the server": the server it was turned on for.
    var server: URL? {
        didSet {
            guard server != oldValue else { return }
            leaving?.task.cancel()
            waits = [:]
            notices = [:]
        }
    }
    /// Those that keep copies (`copiesV1`).
    private var servers: Set<URL> = []
    /// The line whose copy is on its way: one at a time, each reads a whole repository.
    var leaving: (key: UUID, task: Task<Void, Never>)?
    var waits: [UUID: Wait] = [:]
    var notices: [UUID: Notice] = [:]
    var told: Set<String> = []

    func note(_ server: URL, keepsCopies: Bool) {
        guard servers.contains(server) != keepsCopies else { return }
        if keepsCopies { servers.insert(server) } else { servers.remove(server) }
        NotificationCenter.default.post(name: .cloudCopiesAvailabilityDidChange, object: self)
    }

    func leaves(on server: URL) -> Bool { server == self.server && servers.contains(server) }

    /// Nil: `server` isn't known to keep any, and nothing was turned on for it.
    func setting(for server: URL) -> Bool? { server == self.server ? true : servers.contains(server) ? false : nil }

    /// Its session left the server's page.
    func forget(_ key: UUID) {
        if leaving?.key == key { leaving?.task.cancel() }
        waits[key] = nil
        notices[key] = nil
    }
}

// MARK: - Copies of sessions left on Nirux Cloud (docs/nirux-cloud.md)

extension NiruxShellView {
    /// Leaves a copy of `task`'s session where its Claude waits since `end`, once its journal says all there is to say.
    func leaveCloudCopy(of task: WorkspaceState, column: ColumnState, waitingSince end: TimeInterval, client: NiruxCloudClient, now: Date) {
        let copies = cloudJournalCenter.copies
        guard let journal = task.cloudJournal, journal.agent == .claude, journal.pendingPaste == nil, let taskID = journal.line.taskID,
              let seen = journal.line.settled, let through = journal.line.runner?.given else { return }
        let key = journal.line.key
        guard copies.leaving == nil, copies.leaves(on: journal.server), end != journal.copy.turn,
              copies.waits[key].map({ $0.turn != end || $0.until <= now }) ?? true
        else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A session's copy on Nirux Cloud")
        copies.leaving = (key, Task { [weak self] in
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                copies.leaving = nil
                self?.followCloudJournalsAway(soon: true)
            }
            // Why: offline, or with words from a screen still to read, reading the code would be for nothing.
            let isUpToDate: Bool
            do {
                isUpToDate = try await client.journal(taskID, after: seen).isEmpty
            } catch {
                _ = self?.noteTurnedDown(error, sentWith: client.token, to: client.server)
                isUpToDate = false
            }
            guard !Task.isCancelled else { return }
            guard isUpToDate else { return self?.putOffCopy(of: key, at: end) ?? () }
            do {
                guard let copy = try await self?.readCopy(of: task, column: column, journal: journal, through: through), !Task.isCancelled,
                      self?.stillWaits(key, since: end) == true else { return }
                task.cloudJournal?.copy.sent.insert(copy.held)
                self?.saveState()
                let receipt = try await client.leave(copy.sent, of: taskID)
                try self?.settleCopy(copy, receipt, of: key, at: end)
            } catch {
                if !Task.isCancelled { self?.copyFailed(error, of: key, at: end, client: client) }
            }
        })
    }

    private func readCopy(of task: WorkspaceState, column: ColumnState, journal: CloudJournal, through: Int) async throws -> CloudCopy {
        let conversation = try claudeConversation(of: task, agentUUID: column.agentUUID ?? "").get()
        let (cwd, isFolder, home, limit) = (task.cwd, task.isFolderTask, sideEffects.homeDirectory(), sideEffects.cloudArchiveLimit)
        return try await Self.detached {
            let memory = ProjectMemory.locate(folder: cwd, home: home, environment: ProcessInfo.processInfo.environment).directory
            return try CloudCopy(
                of: .init(session: conversation.sessionID, transcript: conversation.transcript, memory: memory, cwd: cwd, isFolder: isFolder),
                after: journal.copy.number, through: through, held: journal.copy.held, limit: limit
            )
        }
    }

    /// The space's sharing or the agent may have moved while the copy was read.
    private func stillWaits(_ key: UUID, since end: TimeInterval) -> Bool {
        let snapshot = readsProcesses()
        guard let task = cloudTask(holding: key), showsInCloud(task) == true,
              case .foreground(let column, let pty, let front)? = cloudAgent(in: task, snapshot: snapshot) else { return false }
        return cloudTurnEnd(of: column, pty: pty, foreground: front, snapshot: snapshot)?.at == end
    }

    private func settleCopy(_ copy: CloudCopy, _ receipt: NiruxCloud.CopyReceipt, of key: UUID, at end: TimeInterval) throws {
        guard let task = cloudTask(holding: key), let last = task.cloudJournal?.copy else { return }
        switch receipt {
        case .taken(let number):
            task.cloudJournal?.copy = .init(number: number, held: copy.held, turn: end)
            cloudJournalCenter.copies.notices[key] = nil
            if !copy.nested.isEmpty {
                let names = copy.nested.formatted()
                tell(names, of: key, in: task, "The copy of “\(task.title)” on Nirux Cloud lacks files of nested repositories: \(names).")
            }
        case .refused(let state) where state.owner == .mac && state.by == .mac:
            // An answer was lost: the next copy follows the one the server has, whole unless it was sent from here.
            let known = last.sent.union(last.held.map { [$0] } ?? []).filter { $0.bytes == state.transcript }
            let held = known.count == 1 ? known.first : nil
            guard state.number != last.number || held != last.held else { throw CloudTask.Failure("The server refused it.") }
            task.cloudJournal?.copy = .init(number: state.number, held: held, turn: held == copy.held ? end : last.turn)
        case .refused:
            // Why: a copy that followed a machine's would erase its work, which this Mac hasn't fetched.
            task.cloudJournal?.copy.turn = end
            tell("elsewhere", of: key, in: task, "“\(task.title)” went on on Nirux Cloud: it took no copy of the last turn here.")
        }
        saveState()
    }

    private func putOffCopy(of key: UUID, at end: TimeInterval, afterOutage: Bool = true, hasFailed: Bool = false) {
        let last = cloudJournalCenter.copies.waits[key].flatMap { $0.turn == end ? $0 : nil }
        let outages = (last?.outages ?? 0) + (afterOutage ? 1 : 0)
        let delay = cloudJournalCenter.retryDelay * pow(2, Double(min(outages, 3)))
        cloudJournalCenter.copies.waits[key] = .init(
            turn: end, until: Date().addingTimeInterval(delay), outages: outages, hasFailed: hasFailed || last?.hasFailed == true
        )
    }

    /// Tried again until it goes when the network or the server failed; else once, for a file may have moved while it was read, then the
    /// next turn's end leaves the next copy.
    private func copyFailed(_ error: Error, of key: UUID, at end: TimeInterval, client: NiruxCloudClient) {
        Self.cloudJournalLogger.error("\(key.uuidString, privacy: .public): copy failed: \(error.localizedDescription, privacy: .private)")
        guard let task = cloudTask(holding: key) else { return }
        let isOutage = switch error as? NiruxCloudClient.Failure {
        case .answered(let status, _)?: status >= 500
        default: noteTurnedDown(error, sentWith: client.token, to: client.server) || error is URLError
        }
        let wait = cloudJournalCenter.copies.waits[key]
        guard isOutage || wait?.turn != end || wait?.hasFailed != true else {
            task.cloudJournal?.copy.turn = end
            saveState()
            let reason = error.localizedDescription
            return tell(reason, of: key, in: task, "Nirux Cloud has no copy of the last turn of “\(task.title)”. \(reason)")
        }
        putOffCopy(of: key, at: end, afterOutage: isOutage, hasFailed: !isOutage)
    }

    private func tell(_ matter: String, of key: UUID, in task: WorkspaceState, _ words: String) {
        let matter = task.profileID + matter
        if !cloudJournalCenter.copies.told.contains(matter) { cloudJournalCenter.copies.notices[key] = .init(matter: matter, words: words) }
    }

    /// Once Nirux is in front: a toast behind another app goes unseen.
    func showCloudCopyNotice() {
        let copies = cloudJournalCenter.copies
        guard stuckWatchTimer == nil, toast == nil, let notice = copies.notices.popFirst()?.value else { return }
        if copies.told.insert(notice.matter).inserted { showToast(notice.words) }
    }
}
