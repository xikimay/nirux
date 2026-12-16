import Foundation
import NiruxCore

@MainActor
final class CloudPresence {
    static func leadID(spaceID: String, server: URL) -> String {
        NiruxCloud.SharedAgent.leadPrefix + CloudTask.digest(server.absoluteString + "\n" + spaceID)
    }

    struct Snapshot: Equatable, Sendable {
        var agents: [NiruxCloud.SharedAgent] = []
        var ordinary: [String] = []
        var journalOnly: [String] = []
        var empty: Bool { agents.isEmpty && ordinary.isEmpty }
    }

    private struct Source: Codable, Sendable {
        let secret: String
        var revision = 0
        var pending = false
        var journals: Set<String> = []
    }

    private let file: URL
    private var source: Source
    private var published: Snapshot?
    private var failed: Snapshot?
    private var next = Date.distantPast
    private var writing = false
    var supported = false
    var pending: Bool { source.pending }
    var journals: Set<String> { source.journals }

    init(server: URL) throws {
        file = Persistence.stateDirectory.appendingPathComponent("CloudPresence/" + CloudTask.digest(server.absoluteString))
        do {
            source = try JSONDecoder().decode(Source.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            source = Source(secret: UUID().uuidString.lowercased())
        }
    }

    func leadSecret() throws -> String {
        if !FileManager.default.fileExists(atPath: file.path) {
            try PrivateFileWrite.write(JSONEncoder().encode(source), to: file)
        }
        return source.secret
    }

    private func save(_ value: Source) async throws {
        try await NiruxShellView.detached { [file] in
            try PrivateFileWrite.write(JSONEncoder().encode(value), to: file)
        }
    }

    func publish(_ snapshot: Snapshot, client: NiruxCloudClient, now: Date, retry: TimeInterval, finished: @escaping (Error?) -> Void) {
        guard supported, !writing, pending || !snapshot.empty, failed != snapshot || now >= next,
              snapshot != published || (!snapshot.agents.isEmpty && now >= next) else { return }
        writing = true
        source.revision += 1
        source.pending = true
        source.journals = Set(snapshot.agents.compactMap(\.journal) + snapshot.ordinary + snapshot.journalOnly)
        let reserved = source
        Task {
            defer { writing = false }
            do {
                // A restart after a lost response must supersede even a request still on its way.
                try await save(reserved)
                try await client.publish(
                    snapshot.agents, ordinary: snapshot.ordinary, journalOnly: snapshot.journalOnly,
                    source: CloudTask.digest(reserved.secret),
                    secret: reserved.secret, revision: reserved.revision
                )
                if snapshot.empty {
                    var cleared = reserved
                    cleared.pending = false
                    cleared.journals = []
                    try await save(cleared)
                    source = cleared
                }
                failed = nil
                published = snapshot
                next = now.addingTimeInterval(45)
                finished(nil)
            } catch {
                failed = snapshot
                published = nil
                next = now.addingTimeInterval(retry)
                finished(error)
            }
        }
    }
}

extension NiruxShellView {
    var needsCloudPresence: Bool {
        let center = cloudJournalCenter
        return center.presence.values.contains(where: \.pending) || workspaces.contains { task in
            guard !task.isClosing, task.isLead || (task.isResident && cloudHolds(task)) else { return false }
            let sharing = cloudSharing(inSpace: task.profileID)
            guard center.showsAllSpaces || sharing.tasks == true else { return false }
            return task.isLead ? sharing.leadID != nil : sharing.profiles
        }
    }

    func syncCloudPresence(server: URL, client: NiruxCloudClient, snapshot: ProcessSnapshot, now: Date) {
        let center = cloudJournalCenter
        guard let presence = center.presence[server], presence.supported else { return }
        var shown = CloudPresence.Snapshot()
        for task in workspaces where !task.isClosing {
            let sharing = cloudSharing(inSpace: task.profileID)
            guard center.showsAllSpaces || sharing.tasks == true else { continue }
            if task.isLead {
                guard let id = sharing.leadID, id == CloudPresence.leadID(spaceID: task.profileID, server: server),
                      leadWorkspace(inSpace: task.profileID) === task, let space = cloudSpace(of: task) else { continue }
                shown.agents.append(.init(
                    id: id, title: Self.leadTitle, space: space, character: nil, cli: nil, status: nil, journal: nil, thread: false
                ))
                continue
            }
            if let online = task.cloudTask, online.server != server { continue }
            let online = task.cloudTask?.id
            let line = task.cloudJournal.flatMap { $0.server == server ? $0.line : nil }
            let journal = online ?? line?.key.uuidString.lowercased()
            guard sharing.profiles else {
                if let journal, presence.journals.contains(journal) { shown.journalOnly.append(journal) }
                continue
            }
            guard task.isResident else {
                if let journal, presence.journals.contains(journal) { shown.ordinary.append(journal) }
                continue
            }
            guard let space = cloudSpace(of: task) else { continue }
            let reading = presenceReading(of: task, online: online, snapshot: snapshot)
            let resume = reading.status == .stopped ? stoppedConversation(of: task, snapshot: snapshot) : nil
            shown.agents.append(.init(
                id: task.id, title: task.title, space: space, character: task.character,
                cli: reading.cli ?? resume?.cli, status: reading.status, journal: journal,
                thread: reading.thread, resumeTarget: resume?.target
            ))
        }
        presence.publish(shown, client: client, now: now, retry: center.retryDelay) { [weak self] error in
            if let error {
                _ = self?.noteTurnedDown(error, sentWith: client.token, to: server)
                Self.cloudJournalLogger.error("Agent presence failed: \(error.localizedDescription, privacy: .private)")
            }
            self?.followCloudJournalsAway(soon: true)
        }
    }

    private func stoppedConversation(of task: WorkspaceState, snapshot: ProcessSnapshot) -> (cli: String, target: UUID)? {
        guard let journal = task.cloudJournal, let binding = journal.conversation,
              stoppedWorker(task, binding: binding, journal: journal, snapshot: snapshot) != nil else { return nil }
        return (journal.agent.rawValue, binding.target)
    }

    private func presenceReading(
        of task: WorkspaceState, online: String?, snapshot: ProcessSnapshot
    ) -> (cli: String?, status: NiruxCloud.Status?, thread: Bool) {
        if let online {
            let summary = cloudStatuses[online]
            return ("claude", summary?.status.flatMap(NiruxCloud.Status.init), true)
        }
        guard !cloudHolds(task), !snapshot.isEmpty, task.missionID == nil || MissionStore.shared.ensureLoaded(),
              let worker = taskWorker(task, snapshot: snapshot), let pty = worker.pty else { return (nil, nil, false) }
        if let deferred = worker.deferredAgent { return (deferred.launch.agent.rawValue, .stopped, false) }
        let front = pty.foregroundProcess(snapshot: snapshot)
        guard let front, let cli = front.interactiveAgent else {
            if let away = worker.survivingForegroundAgent(in: snapshot) {
                let thread = task.cloudJournal.map { journal in
                    guard !journal.line.isLost, journal.agent.rawValue == away.rawValue,
                          let owner = journal.questionOwner, owner.shellPID == pty.shellPID else { return false }
                    return owner.process == worker.lastForegroundAgent?.instance && snapshot.contains(owner.process)
                }
                return (away.rawValue, nil, thread == true)
            }
            let stopped = pty.hasExited || front.map { $0.instance.pid == pty.shellPID && Shell.isShell($0.name) } == true
            return (nil, stopped ? .stopped : nil, false)
        }
        let activity = pty.taskActivity(foreground: front, status: pty.cachedAgentState)
        let status: NiruxCloud.Status? = switch activity.status {
        case .working: .working
        case .needsAttention where cli.statusSource == .output && pty.agentAttentionReason == nil: nil
        case .needsAttention: .needsYou
        case .idle: .idle
        }
        let thread = task.cloudJournal.map { journal in
            guard !journal.line.isLost, journal.agent.rawValue == cli.rawValue else { return false }
            if let known = cloudJournalCenter.workers[journal.line.key] {
                guard known.column == worker.id && known.agent.instance == front.instance else { return false }
            } else {
                // Before the next turn hook, the restored owner proves the thread only.
                guard cli == .claude, journal.line.taskID != nil, journal.pendingPaste == nil,
                      !pty.hasExited, pty.agentTurnEmitter == nil,
                      let owner = journal.questionOwner, owner.process == front.instance,
                      owner.process.startedAt > 0, snapshot.hasExecuted(owner.process.pid),
                      pty.isProcessInForegroundJob(owner.process, snapshot: snapshot),
                      case .returned(let original, _, _)? = cloudAgent(in: task, snapshot: snapshot),
                      original === worker else { return false }
                guard let binding = journal.conversation else { return !worker.claudeHooksFired(by: front.instance) }
                guard binding.process == front.instance else { return false }
            }
            guard let binding = journal.conversation else { return true }
            return worker.agentUUID == binding.worker && conversation(of: worker, foreground: front) == binding.session
        }
        return (cli.rawValue, status, thread == true)
    }
}
