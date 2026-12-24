import Foundation
import NiruxCore

extension Notification.Name {
    static let cloudCopiesAvailabilityDidChange = Notification.Name("Nirux.cloudCopiesAvailabilityDidChange")
}

/// What the shell keeps between heartbeats for the copies it leaves on Nirux Cloud.
@MainActor
final class CloudCopies {
    /// When a copy goes again, and whether one failed already at that turn's end.
    struct Wait {
        let moment: CloudJournal.Copy.Moment
        let until: Date
        let failed: Bool
    }

    /// Settings › Nirux Cloud, "Leave a copy of each session on the server": the server it was turned on for.
    var server: URL?
    /// Those that keep copies (`copiesV1`).
    private(set) var servers: Set<URL> = []
    /// The line whose copy is on its way: one at a time, each reads a whole repository.
    var leaving: UUID?
    var waits: [UUID: Wait] = [:]
    /// What the user was told, once per space.
    var told: Set<String> = []

    func note(_ server: URL, keepsCopies: Bool) {
        guard servers.contains(server) != keepsCopies else { return }
        if keepsCopies { servers.insert(server) } else { servers.remove(server) }
        NotificationCenter.default.post(name: .cloudCopiesAvailabilityDidChange, object: self)
    }

    /// Nil: `server` keeps none.
    func isOn(for server: URL) -> Bool? { servers.contains(server) ? server == self.server : nil }
}

// MARK: - Copies of sessions left on Nirux Cloud (docs/nirux-cloud.md)

extension NiruxShellView {
    /// Leaves a copy of `task`'s session where its Claude waits since `end`, once its journal says all there is to say.
    func leaveCloudCopy(of task: WorkspaceState, column: ColumnState, waitingSince end: TimeInterval, client: NiruxCloudClient, now: Date) {
        let copies = cloudJournalCenter.copies
        guard let journal = task.cloudJournal, journal.agent == .claude, let taskID = journal.line.taskID, let through = journal.line.settled else { return }
        let key = journal.line.key
        let moment = CloudJournal.Copy.Moment(turnEndedAt: end, through: through)
        guard copies.leaving == nil, copies.isOn(for: journal.server) == true, moment != journal.copy.moment,
              copies.waits[key].map({ $0.moment != moment || $0.until <= now }) ?? true
        else { return }
        copies.leaving = key
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A session's copy on Nirux Cloud")
        Task { [weak self] in
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                copies.leaving = nil
                self?.followCloudJournalsAway(soon: true)
            }
            // Why: offline, or with words from a screen still to read, reading the code would be for nothing.
            let isUpToDate: Bool
            do {
                isUpToDate = try await client.journal(taskID, after: through).isEmpty
            } catch {
                _ = self?.noteTurnedDown(error, sentWith: client.token, to: client.server)
                isUpToDate = false
            }
            guard isUpToDate else { return self?.putOffCopy(of: key, at: moment) ?? () }
            do {
                guard let copy = try await self?.readCopy(of: task, column: column, journal: journal, through: through),
                      self?.stillWaits(key, since: end) == true else { return }
                let receipt = try await client.leave(copy.sent, of: taskID)
                try self?.settleCopy(copy, receipt, of: key, at: moment)
            } catch {
                self?.copyFailed(error, of: key, at: moment)
            }
        }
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

    /// The switch, the space's sharing or the agent may have moved while the copy was read.
    private func stillWaits(_ key: UUID, since end: TimeInterval) -> Bool {
        let snapshot = readsProcesses()
        guard let task = cloudTask(holding: key), showsInCloud(task) == true, let server = task.cloudJournal?.server,
              cloudJournalCenter.copies.isOn(for: server) == true,
              case .foreground(let column, let pty, let front)? = cloudAgent(in: task, snapshot: snapshot) else { return false }
        return cloudTurnEnd(of: column, pty: pty, foreground: front, snapshot: snapshot)?.at == end
    }

    private func settleCopy(_ copy: CloudCopy, _ receipt: NiruxCloud.CopyReceipt, of key: UUID, at moment: CloudJournal.Copy.Moment) throws {
        guard let task = cloudTask(holding: key), let last = task.cloudJournal?.copy else { return }
        switch receipt {
        case .taken(let number):
            task.cloudJournal?.copy = .init(number: number, held: copy.held, moment: moment)
            if !copy.nested.isEmpty {
                let names = copy.nested.formatted()
                tellOnce(names, in: task, "The copy of “\(task.title)” on Nirux Cloud goes without what changed in \(names): a repository of its own.")
            }
        case .refused(let state) where state.owner == .mac && state.by == .mac:
            // The Mac's own, its answer lost: the next one follows it, whole.
            let next = CloudJournal.Copy(number: state.number, held: nil, moment: last.moment)
            guard next != last else { throw CloudTask.Failure("The server refused it.") }
            task.cloudJournal?.copy = next
        case .refused:
            Self.cloudJournalLogger.notice("\(key.uuidString, privacy: .public): no copy taken, the session left this Mac")
            task.cloudJournal?.copy.moment = moment
        }
        saveState()
    }

    private func putOffCopy(of key: UUID, at moment: CloudJournal.Copy.Moment, failed: Bool = false) {
        let copies = cloudJournalCenter.copies
        let before = copies.waits[key].map { $0.moment == moment && $0.failed } ?? false
        copies.waits[key] = .init(moment: moment, until: Date().addingTimeInterval(cloudJournalCenter.retryDelay), failed: failed || before)
    }

    /// Tried once more, for a file may have moved while it was read; then the next turn's end leaves the next copy.
    private func copyFailed(_ error: Error, of key: UUID, at moment: CloudJournal.Copy.Moment) {
        let copies = cloudJournalCenter.copies
        Self.cloudJournalLogger.error("\(key.uuidString, privacy: .public): copy failed: \(error.localizedDescription, privacy: .private)")
        guard let task = cloudTask(holding: key) else { return }
        guard let wait = copies.waits[key], wait.moment == moment, wait.failed else { return putOffCopy(of: key, at: moment, failed: true) }
        copies.waits[key] = nil
        task.cloudJournal?.copy.moment = moment
        saveState()
        let reason = error.localizedDescription
        tellOnce(reason, in: task, "Nirux Cloud has no copy of the last turn of “\(task.title)”. \(reason)")
    }

    private func tellOnce(_ matter: String, in task: WorkspaceState, _ words: String) {
        if cloudJournalCenter.copies.told.insert(task.profileID + matter).inserted { showToast(words) }
    }
}
