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

    struct Removal {
        /// Nil while the server is asked.
        let next: Date?
        let failures: Int

        var isAsking: Bool { next == nil }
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
    /// Lines whose session went on on a machine, their agent still to stop here.
    var departed: Set<UUID> = []
    /// When the server last said a line's session is still this Mac's.
    var heardHere: [UUID: TimeInterval] = [:]
    /// Those whose Claude waits for the user's words at its prompt.
    var typed: Set<UUID> = []
    /// When the server is asked where a line's session is, after it refused a write.
    var asks: [UUID: Date] = [:]
    /// The requests to remove a line's copy, until the server's yes.
    var removals: [UUID: Removal] = [:]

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
        asks[key] = nil
        departed.remove(key)
        heardHere[key] = nil
        typed.remove(key)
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
        guard copies.leaving == nil, copies.removals[key]?.isAsking != true, copies.leaves(on: journal.server), end != journal.copy.turn,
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
                task.cloudJournal?.copy.send(copy.left)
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
                after: journal.copy.number, through: through, held: journal.copy.left?.held, limit: limit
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
            task.cloudJournal?.copy = .init(number: number, left: copy.left, turn: end)
            cloudJournalCenter.copies.notices[key] = nil
            if !copy.nested.isEmpty {
                let names = copy.nested.formatted()
                tell(names, of: key, in: task, "The copy of “\(task.title)” on Nirux Cloud lacks files of nested repositories: \(names).")
            }
        case .refused(let state) where state.hasLeft(after: last.number):
            // Why: a copy that followed a machine's would erase its work, which this Mac hasn't fetched.
            task.cloudJournal?.copy.turn = end
            hearDeparture(of: key)
        case .refused(let state):
            // An answer was lost: the next copy follows the one the server has, whole unless it was sent from here.
            let candidates = (last.left.map { [$0] } ?? []) + last.sent
            let known = candidates.filter { $0.held.bytes == state.transcript }
            let left = Set(known.map(\.held)).count == 1 ? known.first : nil
            guard state.number != last.number || left?.held != last.left?.held else { throw CloudTask.Failure("The server refused it.") }
            task.cloudJournal?.copy = .init(
                number: state.number, left: left, sent: left == nil ? candidates : [], turn: left?.held == copy.held ? end : last.turn
            )
        }
        saveState()
    }

    /// The session of the line `key` went on on a machine: at the next heartbeat its agent stops here (`followDeparture`).
    func hearDeparture(of key: UUID) {
        guard let task = cloudTask(holding: key), task.cloudTask == nil, let copy = task.cloudJournal?.copy else { return }
        // Why: without the copy it went on from, Resume Here couldn't tell this Mac's work from the machine's.
        guard copy.oldest != nil else {
            return tell("\(key) elsewhere", of: key, in: task,
                        "“\(task.title)” goes on on Nirux Cloud too, and this Mac doesn’t know from which copy: it can’t bring it back here.")
        }
        if cloudJournalCenter.copies.departed.insert(key).inserted { followCloudJournalsAway(soon: true) }
    }

    /// Whether `journal`'s session left this Mac. A write refused doesn't say it: the server is asked, and one still here speaks again.
    func hasDeparted(_ journal: CloudJournal, client: NiruxCloudClient, now: Date) -> Bool {
        let copies = cloudJournalCenter.copies, key = journal.line.key
        if journal.line.isLost, journal.copy.oldest != nil, let id = journal.line.taskID, copies.asks[key] ?? .distantPast <= now {
            copies.asks[key] = .distantFuture
            Task { [weak self] in
                do {
                    let state = try await client.directMail(id, line: key, offering: nil).copy
                    copies.asks[key] = Date().addingTimeInterval(60)
                    guard let self, let state, let task = cloudTask(holding: key), let journal = task.cloudJournal, journal.line.isLost else { return }
                    guard !state.hasLeft(after: journal.copy.number) else { return hearDeparture(of: key) }
                    task.cloudJournal = journal.handedOver
                    saveState()
                } catch NiruxCloudClient.Failure.answered(status: 404, _?) {
                    // Why: the server forgot the whole task, its copy too: the session is this Mac's alone.
                    copies.forget(key)
                    _ = self?.settleRemoval(.taken(number: 0), of: key)
                } catch {
                    copies.asks[key] = Date().addingTimeInterval(self?.cloudJournalCenter.retryDelay ?? 0)
                }
            }
        }
        return copies.departed.contains(key)
    }

    /// Whether the server may hold a copy of `journal`'s session that has to go: its switch is off, or the session left the server's page.
    /// A session that runs there keeps the copy it started from.
    func mustRemoveCopy(of journal: CloudJournal) -> Bool {
        guard journal.copy.oldest != nil, journal.line.taskID != nil else { return false }
        return journal.retiredAt != nil
            || cloudJournalCenter.copies.server != journal.server && !cloudJournalCenter.copies.departed.contains(journal.line.key)
            && cloudTask(holding: journal.line.key).map(cloudHolds) != true
    }

    /// When the server is next asked to remove that copy; nil while it answers.
    func copyRemovalDue(of journal: CloudJournal, now: Date) -> Date? {
        // Why: a refused write asks where the session is, which only a copy lets this Mac understand (`hasDeparted`).
        guard mustRemoveCopy(of: journal), journal.retiredAt != nil || !journal.line.isLost else { return nil }
        return cloudJournalCenter.copies.removals[journal.line.key].map(\.next) ?? now
    }

    /// How many `server` may hold, and how many of them have to go.
    func cloudCopies(on server: URL) -> (held: Int, toRemove: Int) {
        let holding = (workspaces.compactMap(\.cloudJournal) + cloudJournalCenter.retiring).filter { $0.server == server && $0.copy.oldest != nil }
        return (holding.count, holding.filter(mustRemoveCopy).count)
    }

    /// Asked until the server answers: a copy is removed once it says so.
    func removeCloudCopy(of journal: CloudJournal, client: NiruxCloudClient, now: Date) {
        let copies = cloudJournalCenter.copies, key = journal.line.key, last = copies.removals[key]
        guard let due = copyRemovalDue(of: journal, now: now), due <= now, let taskID = journal.line.taskID, copies.leaving?.key != key else { return }
        copies.removals[key] = .init(next: nil, failures: last?.failures ?? 0)
        // Why: with its answer lost and the switch on again, this turn's copy has to go again.
        cloudTask(holding: key)?.cloudJournal?.copy.turn = nil
        Task { [weak self] in
            var isSettled = false
            do {
                isSettled = self?.settleRemoval(try await client.removeCopy(journal.copy.number, of: taskID), of: key) ?? true
            } catch NiruxCloudClient.Failure.answered(status: 404, _?) {
                // Why: the server forgot the whole task. Without the route, it would give no reason.
                isSettled = self?.settleRemoval(.taken(number: 0), of: key) ?? true
            } catch {
                _ = self?.noteTurnedDown(error, sentWith: client.token, to: client.server)
            }
            let failures = last?.failures ?? 0, delay = (self?.cloudJournalCenter.retryDelay ?? 0) * pow(2, Double(min(failures, 7)))
            copies.removals[key] = isSettled ? nil : .init(next: Date().addingTimeInterval(delay), failures: failures + 1)
            self?.followCloudJournalsAway(soon: true)
        }
    }

    /// Whether the server said something new.
    private func settleRemoval(_ receipt: NiruxCloud.CopyReceipt, of key: UUID) -> Bool {
        guard var journal = cloudJournal(key) else { return true }
        let number = journal.copy.number
        switch receipt {
        case .taken(let number): journal.copy = .init(number: number)
        case .refused(let state) where state.hasLeft(after: number):
            // Why: a machine has the session, and what it goes on from.
            guard journal.retiredAt != nil else {
                hearDeparture(of: key)
                return false
            }
            journal.copy = .init(number: state.number)
        case .refused(let state): journal.copy.number = state.number
        }
        updateCloudJournal(journal)
        saveState()
        forgetTokenOfFormerServer(journal.server)
        NotificationCenter.default.post(name: .cloudCopiesAvailabilityDidChange, object: cloudJournalCenter.copies)
        return journal.copy.oldest == nil || journal.copy.number != number
    }

    /// Settings › Nirux Cloud kept it to have the copies removed.
    func forgetTokenOfFormerServer(_ server: URL) {
        // Why: settings that can't be read don't make the server in use a former one.
        guard let settings = Persistence.load()?.settings, settings.cloudServer.flatMap(NiruxCloud.serverURL) != server, cloudCopies(on: server).held == 0, cloudTaskCount(on: server) == 0 else { return }
        do {
            try sideEffects.forgetCloudToken(server)
        } catch {
            Self.cloudJournalLogger.error("a former server's token kept: \(error.localizedDescription, privacy: .private)")
        }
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

    func tell(_ matter: String, of key: UUID, in task: WorkspaceState, _ words: String) {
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
