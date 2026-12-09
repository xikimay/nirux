import AppKit
import NiruxCore
import os

// MARK: - Tasks shown in Nirux Cloud (docs/nirux-cloud.md)

/// What the shell keeps between heartbeats for the tasks it shows in Nirux
/// Cloud.
@MainActor
final class CloudJournalCenter {
    /// Space Settings › Defaults, "Show tasks in Nirux Cloud", per space.
    var settings: [String: FileBackedValue<Bool>] = [:]
    /// Settings › Nirux Cloud's server, read again each minute: it is in
    /// the state file.
    var server: (url: URL?, readAt: Date)?
    /// Each server's client, read again each minute: its token is in the
    /// Keychain.
    var clients: [URL: (client: NiruxCloudClient?, readAt: Date)] = [:]
    /// The protocol each server speaks; tasks a Mac runs need 2.
    var protocols: [URL: Int] = [:]
    /// Workspaces whose step, or servers whose protocol, is on its way.
    var performing: Set<String> = []
    /// When a failed request may go again, per workspace or server.
    var retryAt: [String: Date] = [:]
    /// How long a failed step waits; tests make it short.
    var retryDelay: TimeInterval = 30
    /// When each task's journal is read next, for the turn end Claude
    /// waits at (`since`, when it ended).
    var reads: [String: (since: TimeInterval, next: Date)] = [:]
    /// Tasks off the page whose journal has nothing left to write.
    var settled: Set<String> = []
    /// Tasks closed before their journal said they stopped.
    var closed: [WorkspaceState] = []
    /// Workspaces that are no tasks, with the folder they were in.
    var notTasks: [String: String] = [:]
}

/// Each Claude task of a space with "Show tasks in Nirux Cloud" on keeps a
/// line to its journal on the server (`NiruxCloud.Line`): where its agent
/// stands, what it says at a turn's end, and the words any screen answers,
/// typed at its prompt once it can take them.
extension NiruxShellView {
    static let cloudJournalLogger = Logger(subsystem: "com.xikimay.nirux", category: "cloudJournal")

    /// Space Settings › Defaults, "Show tasks in Nirux Cloud".
    func showsTasksInCloud(inSpace spaceID: String) -> Bool {
        if let setting = cloudJournalCenter.settings[spaceID] { return setting.value }
        guard let store = SpaceDefaultsStore(spaceID: spaceID) else { return SpaceDefaults().showsTasksInCloud }
        let setting = FileBackedValue(url: store.fileURL, read: { _ in store.load().defaults.showsTasksInCloud }, write: { _, _ in })
        cloudJournalCenter.settings[spaceID] = setting
        return setting.value
    }

    /// Each heartbeat, each task shown says where its agent stands, gives
    /// the answer it can give now, and performs its next step.
    func syncCloudJournals(snapshot: ProcessSnapshot) {
        let now = Date()
        let center = cloudJournalCenter
        let shown = workspaces.filter { !$0.isClosing && !cloudHolds($0) && showsTasksInCloud(inSpace: $0.profileID) }
        let shownIDs = Set(shown.map(\.id))
        center.settled.subtract(shownIDs)
        center.closed.removeAll { center.settled.contains($0.id) }
        for workspace in workspaces + center.closed where workspace.cloudJournal != nil && !shownIDs.contains(workspace.id) {
            retireCloudJournal(of: workspace, now: now)
        }
        let server = shown.isEmpty ? nil : cloudJournalServer(now: now)
        let client = server.flatMap { cloudJournalClient(for: $0, now: now) }
        let speaks = server.flatMap { server in client.map { speaksMacTasks(server, client: $0, now: now) } } ?? false
        journalFinalMessages(speaks)
        // A process table that couldn't be read would read as Claude gone.
        guard speaks, let server, let client, !snapshot.isEmpty else { return }
        for workspace in shown {
            guard let column = taskWorker(workspace, snapshot: snapshot) else { continue }
            let foreground = column.pty?.foregroundProcess(snapshot: snapshot)
            let claude = foreground?.interactiveAgent == .claude ? column.pty : nil
            // A journal on a server no longer set says it stopped there first.
            if let journal = workspace.cloudJournal, journal.server != server {
                retireCloudJournal(of: workspace, now: now)
                guard center.settled.contains(workspace.id) else { continue }
            }
            let held = workspace.cloudJournal.flatMap { $0.server == server ? $0.line : nil }
            guard held != nil || (claude != nil && isCloudTask(workspace)) else { continue }
            var line = held ?? NiruxCloud.Line(key: UUID())
            if line.step == .launch { line = line.after(.launched(keys: UUID())) }
            let stops = claude.map { cloudStops(of: $0, foreground: foreground) } ?? []
            for event in cloudAgentEvents(of: column, claude: claude, foreground: foreground, at: stops) {
                line = line.after(.agent(event))
            }
            workspace.cloudJournal = CloudJournal(server: server, line: line)
            if let claude { giveCloudAnswer(in: workspace, pty: claude, foreground: foreground, snapshot: snapshot) }
            let waitsSince = stops.isEmpty ? nil : claude?.agentLastTurnEndedAt
            performCloudStep(of: workspace, on: server, client: client, waitsSince: waitsSince, now: now)
        }
    }

    /// What a task's Claude said at the end of a turn.
    func cloudJournalSaid(_ words: String, by column: ColumnState, in workspace: WorkspaceState) {
        guard let line = workspace.cloudJournal?.line, !cloudHolds(workspace), showsTasksInCloud(inSpace: workspace.profileID),
              taskWorker(workspace, snapshot: ProcessSnapshot()) === column
        else { return }
        workspace.cloudJournal?.line = line.after(.agent(.said(words)))
    }

    /// A task off the server's page (closed, sent online, its space's
    /// switch off, or its journal on a server no longer set): its open
    /// question closes unanswered and it shows as stopped, once its journal
    /// is read back. Each heartbeat goes on until nothing is left to write.
    func retireCloudJournal(of workspace: WorkspaceState, now: Date) {
        let center = cloudJournalCenter
        guard var line = workspace.cloudJournal?.line, let server = workspace.cloudJournal?.server,
              !center.settled.contains(workspace.id)
        else { return }
        for event in [NiruxCloud.Runner.Event.waits(at: []), .status(.stopped)] { line = line.after(.agent(event)) }
        workspace.cloudJournal?.line = line
        guard line.taskID != nil, let client = cloudJournalClient(for: server, now: now) else {
            center.settled.insert(workspace.id)
            return
        }
        switch line.step {
        case .write?, .resume?: performCloudStep(of: workspace, on: server, client: client, waitsSince: nil, now: now)
        case .read?, .start?, .launch?, nil: center.settled.insert(workspace.id)
        }
    }

    /// Closing `workspace`: its journal says it stopped, even once it's gone.
    func closeCloudJournal(of workspace: WorkspaceState) {
        guard workspace.cloudJournal != nil else { return }
        cloudJournalCenter.closed.append(workspace)
        retireCloudJournal(of: workspace, now: Date())
    }

    /// The stop of the turn end at `endedAt`.
    static func cloudTurnStop(_ endedAt: TimeInterval) -> String {
        "turn-\(Int((endedAt * 1000).rounded()))"
    }

    /// Hook receivers keep Claude's final messages while a task shows
    /// (`TurnEndMarker`).
    private func journalFinalMessages(_ journals: Bool) {
        let hooks = AgentHookCenter.shared
        guard hooks.journalsFinalMessages != journals else { return }
        hooks.journalsFinalMessages = journals
        NiruxApp.publishAccountMarker(readsFinalMessages: hooks.readsFinalMessages, triagesCI: NiruxApp.currentTriageCIFailures())
    }

    private func cloudJournalServer(now: Date) -> URL? {
        if let held = cloudJournalCenter.server, now.timeIntervalSince(held.readAt) < 60 { return held.url }
        let url = Self.currentCloudServer()
        cloudJournalCenter.server = (url, now)
        return url
    }

    private func cloudJournalClient(for server: URL, now: Date) -> NiruxCloudClient? {
        if let held = cloudJournalCenter.clients[server], now.timeIntervalSince(held.readAt) < 60 { return held.client }
        let client = (try? cloudClient(for: server)).flatMap { $0 }
        cloudJournalCenter.clients[server] = (client, now)
        return client
    }

    /// `isTask`, which reads files, asked again of a workspace that is
    /// none only once it moved.
    private func isCloudTask(_ workspace: WorkspaceState) -> Bool {
        if cloudJournalCenter.notTasks[workspace.id] == workspace.cwd { return false }
        let isTask = Self.isTask(workspace)
        cloudJournalCenter.notTasks[workspace.id] = isTask ? nil : workspace.cwd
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
        of column: ColumnState, claude: PtySession?, foreground: ForegroundProcess?, at stops: [NiruxCloud.Runner.Stop]
    ) -> [NiruxCloud.Runner.Event] {
        guard let claude else { return [.waits(at: []), .status(.stopped)] }
        let status: NiruxCloud.Status = switch claude.cachedAgentState {
        case .working: .working
        case .needsAttention: .needsYou
        case .idle: .idle
        }
        let session = column.confirmedClaudeSessionID(foregroundProcess: foreground).map { [NiruxCloud.Runner.Event.session($0)] } ?? []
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
        guard case .text(let words) = answer.reply, let input = TypedPromptSanitizer.terminalInput(for: words) else {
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

    /// One request at a time per task. Writes follow each other at once.
    /// The journal is read only while Claude waits at a turn's end
    /// (`waitsSince`, when it ended), every tenth of that wait, from 2 s
    /// to 5 min. A failure the line can't take waits `retryDelay`.
    private func performCloudStep(of workspace: WorkspaceState, on server: URL, client: NiruxCloudClient, waitsSince: TimeInterval?, now: Date) {
        let center = cloudJournalCenter
        let id = workspace.id
        guard let step = workspace.cloudJournal?.line.step, step != .launch, !center.performing.contains(id),
              center.retryAt[id].map({ $0 <= now }) ?? true
        else { return }
        if case .read = step {
            guard let waitsSince else { return }
            if let read = center.reads[id], read.since == waitsSince, read.next > now { return }
            let waited = now.timeIntervalSince1970 - waitsSince
            center.reads[id] = (waitsSince, now.addingTimeInterval(min(max(waited / 10, 2), 300)))
        }
        let key = workspace.cloudJournal?.line.key
        center.performing.insert(id)
        // Held until it lands: a task closed meanwhile still says it stopped.
        Task { [weak self, workspace] in
            let event: NiruxCloud.Line.Event?
            do {
                event = try await self?.cloudEvent(of: step, in: workspace, client: client)
            } catch {
                event = NiruxCloud.Line.Event(failing: step, with: error)
                if event == nil { center.retryAt[id] = Date().addingTimeInterval(center.retryDelay) }
                Self.cloudJournalLogger.error("\(id, privacy: .public): step failed: \(error.localizedDescription, privacy: .public)")
            }
            center.performing.remove(id)
            guard let self, let event, let journal = workspace.cloudJournal, journal.server == server, journal.line.key == key else { return }
            let line = journal.line.after(event)
            workspace.cloudJournal?.line = line
            switch line.step {
            case .write?, .resume?, .start?: performCloudStep(of: workspace, on: server, client: client, waitsSince: waitsSince, now: Date())
            case .launch?, .read?, nil: break
            }
        }
    }

    private func cloudEvent(of step: NiruxCloud.Line.Step, in workspace: WorkspaceState, client: NiruxCloudClient) async throws -> NiruxCloud.Line.Event? {
        let taskID = workspace.cloudJournal?.line.taskID ?? ""
        switch step {
        case .launch:
            return nil
        case .start(let key):
            return .started(taskID: try await client.startOnMac(title: workspace.title, agent: .claude, workspace: .folder, key: key))
        case .write(let kept):
            _ = try await client.append(kept.data, to: taskID, key: kept.key)
            return .wrote(kept.key)
        case .read(let after):
            return .read(try await client.journal(taskID, after: after))
        case .resume:
            let journal = try await client.wholeJournal(taskID)
            let snapshot = ProcessSnapshot()
            let column = taskWorker(workspace, snapshot: snapshot)
            let foreground = column?.pty?.foregroundProcess(snapshot: snapshot)
            let claude = foreground?.interactiveAgent == .claude ? column?.pty : nil
            return .resumed(journal, at: claude.map { cloudStops(of: $0, foreground: foreground) } ?? [])
        }
    }
}
