import AppKit
import NiruxCore
import os

// MARK: - Tasks shown in Nirux Cloud (docs/nirux-cloud.md)

/// What the shell keeps between heartbeats for the tasks it shows in Nirux
/// Cloud.
@MainActor
final class CloudJournalCenter {
    /// Space Settings › Defaults, "Show tasks in Nirux Cloud", per space.
    var settings: [String: FileBackedValue<Bool?>] = [:]
    /// Settings › Nirux Cloud's server, read again each minute: it is in
    /// the state file.
    var server: (url: URL?, readAt: Date)?
    /// Each server's client as the Keychain last answered, asked again
    /// each minute: nil without a token.
    var clients: [URL: (answer: Result<NiruxCloudClient?, Error>, readAt: Date)] = [:]
    /// The protocol each server speaks; tasks a Mac runs need 2.
    var protocols: [URL: Int] = [:]
    /// Lines whose step, or servers whose protocol, is on its way.
    var performing: Set<String> = []
    /// When a failed request may go again, per line or server.
    var retryAt: [String: Date] = [:]
    /// How long a failed step waits; tests make it short.
    var retryDelay: TimeInterval = 30
    /// When each line's journal is read next, for the turn end Claude
    /// waits at (`since`, when it ended).
    var reads: [String: (since: TimeInterval, next: Date)] = [:]
    /// Journals of tasks off the server's page, written until they say the
    /// task stopped there; saved with the state.
    var retiring: [CloudJournal] = []
    /// Workspaces that are no tasks: the folder they were in, and when.
    var notTasks: [String: (cwd: String, at: Date)] = [:]
}

/// Each Claude task of a space with "Show tasks in Nirux Cloud" on keeps a
/// line to its journal on the server (`NiruxCloud.Line`): where its agent
/// stands, what it says at a turn's end, and the words any screen answers,
/// typed at its prompt once it can take them.
extension NiruxShellView {
    static let cloudJournalLogger = Logger(subsystem: "com.xikimay.nirux", category: "cloudJournal")

    /// Space Settings › Defaults, "Show tasks in Nirux Cloud": nil while
    /// its file can't be read.
    func showsTasksInCloud(inSpace spaceID: String) -> Bool? {
        if let setting = cloudJournalCenter.settings[spaceID] { return setting.value }
        guard let store = SpaceDefaultsStore(spaceID: spaceID) else { return SpaceDefaults().showsTasksInCloud }
        let setting = FileBackedValue<Bool?>(url: store.fileURL, read: { _ in
            let loaded = store.load()
            return loaded.isRead ? loaded.defaults.showsTasksInCloud : nil
        }, write: { _, _ in })
        cloudJournalCenter.settings[spaceID] = setting
        return setting.value
    }

    /// Whether `workspace` shows in Nirux Cloud: nil while its space's
    /// switch can't be read.
    private func showsInCloud(_ workspace: WorkspaceState) -> Bool? {
        workspace.isClosing || cloudHolds(workspace) ? false : showsTasksInCloud(inSpace: workspace.profileID)
    }

    /// Each heartbeat, each task shown says where its agent stands, gives
    /// the answer it can give now, and performs its next step.
    func syncCloudJournals(snapshot: ProcessSnapshot) {
        let now = Date()
        let shown = workspaces.filter { showsInCloud($0) == true }
        // Unknown while the state can't be read: nothing moves.
        guard let server = shown.isEmpty ? .some(nil) : cloudJournalServer(now: now) else { return }
        // Another server set, or none: the task starts over there. A switch
        // that can't be read leaves it as it is.
        for workspace in workspaces {
            guard let journal = workspace.cloudJournal, let isShown = showsInCloud(workspace), !isShown || journal.server != server
            else { continue }
            retireCloudJournal(of: workspace)
        }
        settleRetiringCloudJournals(now: now)
        let client = server.flatMap { cloudJournalClient(for: $0, now: now) }
        let speaks = server.flatMap { server in client.map { speaksMacTasks(server, client: $0, now: now) } } ?? false
        journalFinalMessages(server.map { cloudJournalCenter.protocols[$0].map { $0 >= 2 } ?? true } ?? false)
        // A process table that couldn't be read would read as Claude gone.
        guard speaks, let server, let client, !snapshot.isEmpty else { return }
        for workspace in shown {
            // No worker (two agents, or its Mission gone): Claude stopped.
            let column = taskWorker(workspace, snapshot: snapshot)
            let foreground = column?.pty?.foregroundProcess(snapshot: snapshot)
            let claude = foreground?.interactiveAgent == .claude ? column?.pty : nil
            guard workspace.cloudJournal != nil || (claude != nil && isCloudTask(workspace, now: now)) else { continue }
            var line = workspace.cloudJournal?.line ?? NiruxCloud.Line(key: UUID())
            if line.step == .launch { line = line.after(.launched(keys: UUID())) }
            let stops = claude.map { cloudStops(of: $0, foreground: foreground) } ?? []
            for event in cloudAgentEvents(of: column, claude: claude, foreground: foreground, at: stops) {
                line = line.after(.agent(event))
            }
            workspace.cloudJournal = CloudJournal(server: server, title: workspace.title, line: line)
            if let claude { giveCloudAnswer(in: workspace, pty: claude, foreground: foreground, snapshot: snapshot) }
            let waitsSince = stops.isEmpty ? nil : claude?.agentLastTurnEndedAt
            performCloudStep(of: line.key, client: client, waitsSince: waitsSince, now: now)
        }
    }

    /// What a task's Claude said at the end of a turn.
    func cloudJournalSaid(_ words: String, by column: ColumnState, in workspace: WorkspaceState) {
        guard let line = workspace.cloudJournal?.line, showsInCloud(workspace) == true,
              taskWorker(workspace, snapshot: ProcessSnapshot()) === column
        else { return }
        workspace.cloudJournal?.line = line.after(.agent(.said(words)))
    }

    /// A task off the server's page (closed, sent online, its space's
    /// switch off) or whose journal is on a server no longer set: its
    /// journal retires there.
    func retireCloudJournal(of workspace: WorkspaceState) {
        guard let journal = workspace.cloudJournal else { return }
        workspace.cloudJournal = nil
        cloudJournalCenter.retiring.append(journal)
    }

    /// Each journal retiring closes its open question unanswered and says
    /// its task stopped, once read back. It goes once nothing is left to
    /// write, or Settings › Nirux Cloud holds no token to write it.
    private func settleRetiringCloudJournals(now: Date) {
        let center = cloudJournalCenter
        var steps: [(key: UUID, client: NiruxCloudClient)] = []
        center.retiring = center.retiring.compactMap { journal in
            var journal = journal
            for event in [NiruxCloud.Runner.Event.waits(at: []), .status(.stopped)] { journal.line = journal.line.after(.agent(event)) }
            let id = journal.line.key.uuidString
            let hasLeft = switch journal.line.step {
            // A start may have reached the server, its answer lost.
            case .write?, .resume?, .start?: true
            case .read?, .launch?, nil: center.performing.contains(id)
            }
            let client = cloudJournalClient(for: journal.server, now: now)
            let hasNoToken = if case .success(nil)? = center.clients[journal.server]?.answer { true } else { false }
            guard hasLeft, !hasNoToken else {
                center.reads[id] = nil
                center.retryAt[id] = nil
                return nil
            }
            if let client { steps.append((journal.line.key, client)) }
            return journal
        }
        for step in steps { performCloudStep(of: step.key, client: step.client, waitsSince: nil, now: now) }
    }

    /// The journal whose line is `key`: a task's, or one retiring.
    private func cloudJournal(_ key: UUID) -> CloudJournal? {
        workspaces.lazy.compactMap(\.cloudJournal).first { $0.line.key == key }
            ?? cloudJournalCenter.retiring.first { $0.line.key == key }
    }

    private func cloudTask(holding key: UUID) -> WorkspaceState? {
        workspaces.first { $0.cloudJournal?.line.key == key }
    }

    /// `line` where its journal is now.
    private func updateCloudJournal(with line: NiruxCloud.Line) {
        if let task = cloudTask(holding: line.key) {
            task.cloudJournal?.line = line
        } else if let index = cloudJournalCenter.retiring.firstIndex(where: { $0.line.key == line.key }) {
            cloudJournalCenter.retiring[index].line = line
        }
    }

    /// The stop of the turn end at `endedAt`.
    static func cloudTurnStop(_ endedAt: TimeInterval) -> String {
        "turn-\(Int((endedAt * 1000).rounded()))"
    }

    /// Hook receivers keep Claude's final messages while a space shows its
    /// tasks on a server set, unless it speaks protocol 1 (`TurnEndMarker`).
    private func journalFinalMessages(_ journals: Bool) {
        let hooks = AgentHookCenter.shared
        guard hooks.journalsFinalMessages != journals else { return }
        hooks.journalsFinalMessages = journals
        NiruxApp.publishAccountMarker(readsFinalMessages: hooks.readsFinalMessages, triagesCI: NiruxApp.currentTriageCIFailures())
    }

    /// A state that can't be read keeps the server last read: nil without
    /// one.
    private func cloudJournalServer(now: Date) -> URL?? {
        let center = cloudJournalCenter
        if let held = center.server, now.timeIntervalSince(held.readAt) < 60 { return held.url }
        guard let state = Persistence.load() else { return center.server.map(\.url) }
        let url = state.settings?.cloudServer.flatMap(NiruxCloud.serverURL)
        center.server = (url, now)
        return url
    }

    private func cloudJournalClient(for server: URL, now: Date) -> NiruxCloudClient? {
        let center = cloudJournalCenter
        if center.clients[server].map({ now.timeIntervalSince($0.readAt) >= 60 }) ?? true {
            center.clients[server] = (Result { try cloudClient(for: server) }, now)
        }
        return try? center.clients[server]?.answer.get()
    }

    /// `isTask`, which reads files: a workspace that is none is asked
    /// again once it moved, or a minute later.
    private func isCloudTask(_ workspace: WorkspaceState, now: Date) -> Bool {
        if let notTask = cloudJournalCenter.notTasks[workspace.id], notTask.cwd == workspace.cwd,
           now.timeIntervalSince(notTask.at) < 60 {
            return false
        }
        let isTask = Self.isTask(workspace)
        cloudJournalCenter.notTasks[workspace.id] = isTask ? nil : (workspace.cwd, now)
        return isTask
    }

    /// Whether `server` keeps tasks a Mac runs, once it said; asked once
    /// per launch, and again a minute after it couldn't answer.
    private func speaksMacTasks(_ server: URL, client: NiruxCloudClient, now: Date) -> Bool {
        let center = cloudJournalCenter
        if let version = center.protocols[server] { return version >= 2 }
        let id = server.absoluteString
        guard !center.performing.contains(id), center.retryAt[id].map({ $0 <= now }) ?? true else { return false }
        center.performing.insert(id)
        Task {
            let version = try? await client.protocolVersion()
            center.performing.remove(id)
            guard let version else {
                center.retryAt[id] = Date().addingTimeInterval(60)
                return
            }
            center.protocols[server] = version
            if version < 2 { Self.cloudJournalLogger.notice("server speaks protocol \(version, privacy: .public): no task shown") }
        }
        return false
    }

    /// Where the column's agent stands; with `claude` nil, Claude stopped.
    private func cloudAgentEvents(
        of column: ColumnState?, claude: PtySession?, foreground: ForegroundProcess?, at stops: [NiruxCloud.Runner.Stop]
    ) -> [NiruxCloud.Runner.Event] {
        guard let claude else { return [.waits(at: []), .status(.stopped)] }
        let status: NiruxCloud.Status = switch claude.cachedAgentState {
        case .working: .working
        case .needsAttention: .needsYou
        case .idle: .idle
        }
        let session = column?.confirmedClaudeSessionID(foregroundProcess: foreground).map { [NiruxCloud.Runner.Event.session($0)] } ?? []
        return [.waits(at: stops), .status(status)] + session
    }

    /// The turn end Claude waits at, quiet at its prompt; none while it
    /// works or a dialog is open.
    private func cloudStops(of pty: PtySession, foreground: ForegroundProcess?) -> [NiruxCloud.Runner.Stop] {
        let endedAt = pty.agentLastTurnEndedAt
        guard endedAt > 0, pty.cachedAgentState != .working, pty.isCurrentTurnEnd(endedAt),
              pty.agentVisibleDialog(foreground: foreground) == nil
        else { return [] }
        return [.init(name: Self.cloudTurnStop(endedAt))]
    }

    /// The oldest answer to the turn end Claude waits at, typed once its
    /// prompt can take it: saved as given first, so that a relaunch never
    /// types it again.
    private func giveCloudAnswer(in workspace: WorkspaceState, pty: PtySession, foreground: ForegroundProcess?, snapshot: ProcessSnapshot) {
        let endedAt = pty.agentLastTurnEndedAt
        guard let answer = workspace.cloudJournal?.line.runner?.toGive.first(where: { $0.stop == Self.cloudTurnStop(endedAt) }) else { return }
        // A slash command, a shell line or a task for the web would run, not answer.
        guard case .text(let words) = answer.reply, let typed = TypedPromptSanitizer.sanitize(words),
              !["/", "!", "&"].contains(where: typed.hasPrefix), let input = TypedPromptSanitizer.terminalInput(for: typed)
        else {
            if let line = workspace.cloudJournal?.line { workspace.cloudJournal?.line = line.after(.agent(.skips(seq: answer.seq))) }
            return
        }
        // A hook still in the queue may say Claude moved on.
        guard AgentHookCenter.shared.drain(), pty.acceptsQuickAnswer(to: endedAt, foreground: foreground),
              let held = workspace.cloudJournal
        else { return }
        workspace.cloudJournal?.line = held.line.after(.agent(.gives(seq: answer.seq)))
        guard saveState(snapshot: snapshot) else {
            workspace.cloudJournal = held
            return
        }
        pty.typePromptFromUser(input)
    }

    /// One request at a time per line. Writes follow each other at once.
    /// The journal is read only while Claude waits at a turn's end
    /// (`waitsSince`, when it ended), every tenth of that wait, from 2 s
    /// to 5 min. A failure the line can't take waits `retryDelay`.
    private func performCloudStep(of key: UUID, client: NiruxCloudClient, waitsSince: TimeInterval?, now: Date) {
        let center = cloudJournalCenter
        let id = key.uuidString
        guard let step = cloudJournal(key)?.line.step, step != .launch, !center.performing.contains(id),
              center.retryAt[id].map({ $0 <= now }) ?? true
        else { return }
        if case .read = step {
            guard let waitsSince else { return }
            if let read = center.reads[id], read.since == waitsSince, read.next > now { return }
            let waited = now.timeIntervalSince1970 - waitsSince
            center.reads[id] = (waitsSince, now.addingTimeInterval(min(max(waited / 10, 2), 300)))
        }
        center.performing.insert(id)
        Task { [weak self] in
            let event: NiruxCloud.Line.Event?
            do {
                event = try await self?.cloudEvent(of: step, on: key, client: client)
            } catch {
                event = NiruxCloud.Line.Event(failing: step, with: error)
                if event == nil { center.retryAt[id] = Date().addingTimeInterval(center.retryDelay) }
                Self.cloudJournalLogger.error("\(id, privacy: .public): step failed: \(error.localizedDescription, privacy: .public)")
            }
            center.performing.remove(id)
            guard let self, let event, let line = cloudJournal(key)?.line.after(event) else { return }
            updateCloudJournal(with: line)
            switch line.step {
            case .write?, .resume?, .start?: performCloudStep(of: key, client: client, waitsSince: waitsSince, now: Date())
            case .launch?, .read?, nil: break
            }
        }
    }

    private func cloudEvent(of step: NiruxCloud.Line.Step, on key: UUID, client: NiruxCloudClient) async throws -> NiruxCloud.Line.Event? {
        let taskID = cloudJournal(key)?.line.taskID ?? ""
        switch step {
        case .launch:
            return nil
        case .start:
            guard let title = cloudJournal(key)?.title else { return nil }
            return .started(taskID: try await client.startOnMac(title: title, agent: .claude, workspace: .folder, key: key))
        case .write(let kept):
            _ = try await client.append(kept.data, to: taskID, key: kept.key)
            return .wrote(kept.key)
        case .read(let after):
            return .read(try await client.journal(taskID, after: after))
        case .resume:
            let journal = try await client.wholeJournal(taskID)
            // A journal retiring waits at no stop.
            let snapshot = ProcessSnapshot()
            let column = cloudTask(holding: key).flatMap { taskWorker($0, snapshot: snapshot) }
            let foreground = column?.pty?.foregroundProcess(snapshot: snapshot)
            let claude = foreground?.interactiveAgent == .claude ? column?.pty : nil
            return .resumed(journal, at: claude.map { cloudStops(of: $0, foreground: foreground) } ?? [])
        }
    }
}
