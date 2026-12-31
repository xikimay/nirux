import AppKit

// MARK: - Send Online / Resume Here

/// A Claude task moves to Nirux Cloud and back, one copy running at a time
/// (specs/Handoff.tla in nirux-cloud): its Claude stops here before the
/// server owns it, and starts here again only once the server handed its
/// conversation back. An unacknowledged import keeps the worker stopped.
extension NiruxShellView {
    /// The worker a task moves with.
    struct CloudWorker {
        let column: ColumnState
        let uuid: String
        let foreground: ProcessInstance?
        let sessionID: String
        let transcript: URL
    }

    /// A move under way, and the step it is at (its row and its terminal say it).
    struct CloudMove {
        enum Direction { case sending(URL), returning }

        let direction: Direction
        var step: String
        /// When the step began: a wait counts from it.
        var since = Date()

        var sendingTo: URL? {
            if case .sending(let server) = direction { return server }
            return nil
        }
    }

    /// How a task's code goes to the server.
    enum CloudRoute: Sendable {
        /// Its folder's archive, made again once Claude stopped.
        case folder(bytes: Int)
        /// The repository's archive (`CloudSnapshot.repositoryArchive`), as made before asking.
        case repository(archive: Data, depth: Int?)
        /// Pushed to origin as a hidden branch, which the server clones: for a repository too
        /// large for the server, chosen apart.
        case hiddenBranch(origin: String, branch: String)
    }

    /// What Send Online knows before it asks: the snapshot, and the route of
    /// its code, or, for a repository too large for the server, why and
    /// the origin the GitHub route could take.
    struct CloudPack: Sendable {
        let taken: CloudSnapshot.Taken
        let route: CloudRoute?
        var oversize: CloudSnapshot.Oversize?
        var origin: String?
    }

    func cloudHolds(_ task: WorkspaceState) -> Bool {
        task.cloudTask != nil || cloudMoves[task.id] != nil
    }

    /// A close aimed at a task Nirux Cloud holds: closed here, its work
    /// there would never come back.
    func refuseClosingOnlineTask(_ task: WorkspaceState) {
        guard cloudMoves[task.id] == nil else {
            return showToast("“\(task.title)” is on its way to or from Nirux Cloud. Close it once that ends.", tone: .error)
        }
        presentBanner("Nirux Cloud holds “\(task.title)”. Close it once it is back here.", actions: [
            ActionBanner.Action(title: cloudLine(task)?.action ?? SidebarView.resumeHereTitle) { [weak self] _ in
                self?.dismissBanner()
                self?.resumeHere(task)
            }
        ])
    }

    func cloudTaskCount(on server: URL) -> Int {
        workspaces.filter { ($0.cloudTask?.server ?? cloudMoves[$0.id]?.sendingTo) == server }.count
    }

    func protectsCloudWorker(_ column: ColumnState, in task: WorkspaceState) -> Bool {
        guard cloudHolds(task), let uuid = column.agentUUID else { return false }
        return task.cloudTask?.workerID.map { $0 == uuid } ?? true
    }

    private func record(_ state: CloudTask?, for task: WorkspaceState) throws {
        let previous = task.cloudTask
        task.cloudTask = state
        guard saveState() else {
            task.cloudTask = previous
            throw CloudTask.Failure("Nirux couldn’t save the handoff. Free disk space and try again.")
        }
        if (previous == nil) != (state == nil) { Self.noteOnlineTask(in: task.profileID) }
    }

    /// The client of `server`, with the token Settings › Nirux Cloud saved
    /// for it; nil without one.
    func cloudClient(for server: URL) throws -> NiruxCloudClient? {
        try sideEffects.cloudToken(server).map { NiruxCloudClient(server: server, token: $0, transport: sideEffects.cloudTransport) }
    }

    /// Resume Here for a task online; Send Online… for a task whose worker
    /// is Claude, once Settings › Nirux Cloud has a server; else nothing.
    func cloudOffer(for task: WorkspaceState) -> WorkspaceSidebarAction? {
        if task.cloudTask != nil { return .resumeHere }
        guard Self.currentCloudServer() != nil, Self.isTask(task), !task.isInactive else { return nil }
        let snapshot = ProcessSnapshot()
        return taskWorker(task, snapshot: snapshot)?.missionAgent(snapshot: snapshot) == .claude ? .sendOnline : nil
    }

    /// Where the task stands while Nirux Cloud holds it, or it moves: its
    /// row and its terminal say it, and what follows "·" last does it
    /// (Resume Here, Retry…).
    func cloudLine(_ task: WorkspaceState, now: Date = Date()) -> SidebarCloudLine? {
        if let move = cloudMoves[task.id] {
            let waited = now.timeIntervalSince(move.since)
            let clock = waited >= 10 ? " · " + Self.clock(waited) : ""
            let headline = move.sendingTo == nil ? "Coming back" : task.cloudTask == nil ? "Not sent yet" : "Going online"
            let place = (move.sendingTo ?? task.cloudTask?.server).map(CloudSettingsPane.name) ?? ""
            return SidebarCloudLine(mark: .working, place: place, headline: headline, detail: move.step + clock)
        }
        guard let online = task.cloudTask else { return nil }
        let place = CloudSettingsPane.name(online.server), agent = online.agent.name
        // Where the task is decides what a click does; a failure says why it stays there.
        let (headline, action, explanation): (String, String, String) = switch online.phase {
        case .importing?:
            ("Sent, unconfirmed", "Recheck", "\(place) hasn’t confirmed it took the task, so \(agent) stays stopped here. Recheck asks it again.")
        case .local?:
            (online.id == nil ? "Not sent" : "Back here", "Restart \(agent)",
             "Its files and its conversation are here: \(agent) restarts in the terminal that sent it.")
        case nil:
            ("Couldn’t come back", "Retry", "The task stays on \(place). Retrying is safe: Nirux checks where the task is before it moves anything.")
        }
        let status = online.phase == nil ? online.id.flatMap { cloudStatuses[$0]?.status } : nil
        let needsYou = status == "needs-you"
        if let failure = online.failure {
            return SidebarCloudLine(
                mark: needsYou ? .needsYou : .error, place: place, headline: headline, detail: (needsYou ? "needs you · " : "") + failure,
                tone: needsYou ? .needsYou : .error, action: action, explanation: explanation
            )
        }
        if online.phase != nil {
            return SidebarCloudLine(
                mark: .idle, place: place, headline: headline, detail: "\(agent) stopped here", action: action, explanation: explanation
            )
        }
        if online.returning {
            return SidebarCloudLine(
                mark: .error, place: place, headline: "Coming back", detail: "interrupted", tone: .error, action: "Resume Here",
                explanation: "Nirux stopped while bringing it back. Resume Here goes on from where it stopped."
            )
        }
        let mark: SidebarRowMark = switch status {
        case "working": .working
        case "needs-you": .needsYou
        default: .idle
        }
        return SidebarCloudLine(
            mark: mark, place: place, headline: "On Nirux Cloud", detail: needsYou ? "needs you" : status,
            tone: needsYou ? .needsYou : .neutral, action: "Resume Here",
            explanation: "It runs on \(place)\(needsYou ? ", where \(agent) waits for an answer in the server’s page" : ""). "
                + "Its \(agent) stopped here so that only one copy runs. Resume Here brings it back; Open Nirux Cloud follows it."
                + (online.departure == nil ? "" : " What this Mac did after the copy it went on from is then kept apart.")
        )
    }

    /// Each held task's worker terminal shows where the task stands, under
    /// a cover that takes its clicks and keys; every other terminal shows
    /// none.
    func showCloudStandings(snapshot: ProcessSnapshot) {
        for task in workspaces {
            let online = task.cloudTask
            let line = online == nil ? nil : cloudLine(task)
            let workerID = online.flatMap { cloudWorkerID(of: task, online: $0) }
            for column in task.columns where column.pty != nil {
                // Why: under the cover, a program that outlived a session's agent couldn't be stopped.
                let isStopping = cloudMoves[task.id] != nil && column.runningOrDeferredAgent(snapshot: snapshot) == online?.agent
                let isInUse = online?.departure != nil && !isStopping && program(in: column, snapshot: snapshot) != nil
                guard let online, let line, let workerID, column.agentUUID == workerID, !isInUse else {
                    column.showCloud(nil, onAction: {}, onOpenPage: {})
                    continue
                }
                let server = online.server
                column.showCloud(
                    line,
                    onAction: { [weak self, weak task] in task.map { self?.resumeHere($0) } },
                    onOpenPage: { [weak self] in self?.openCloudPage(server) }
                )
            }
        }
    }

    /// The terminal that sent the task, by its agent's id: an older record
    /// has none, and the session ledger knows it.
    func cloudWorkerID(of task: WorkspaceState, online: CloudTask) -> String? {
        online.workerID ?? sessionLedger.sessions(inSpace: task.profileID)
            .first { $0.workspaceID == task.id && $0.sessionID == online.sessionID }?.agentUUID
    }

    /// "1:05".
    static func clock(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }

    /// The move's step, said on the row; the wait counts from a new one.
    private func step(_ task: WorkspaceState, _ text: String) {
        guard let move = cloudMoves[task.id], move.step != text else { return }
        cloudMoves[task.id] = CloudMove(direction: move.direction, step: text)
        updateSidebar()
    }

    /// Why `task` can't go online now; else its worker, at its prompt:
    /// no turn running, no dialog open, nothing typed.
    func cloudWorker(_ task: WorkspaceState) -> Result<CloudWorker, CloudTask.Failure> {
        guard !task.isLead, task.cloudJournal?.leadGeneration == nil else {
            return .failure(.init("The Lead stays on this Mac."))
        }
        if task.cloudTask != nil { return .failure(.init("This task is already online.")) }
        guard !resumingTasks.contains(task.id), !task.isClosing, !task.isInactive, workspaces.contains(where: { $0 === task }) else {
            return .failure(.init("The task is closing or switching CLI."))
        }
        let snapshot = ProcessSnapshot()
        guard let column = taskWorker(task, snapshot: snapshot), column.missionAgent(snapshot: snapshot) == .claude,
              let uuid = column.agentUUID, let pty = column.pty, !column.isClosing, !column.isRestartingShell
        else { return .failure(.init("Send Online takes a task whose worker is Claude Code.")) }
        let conversation: (sessionID: String, transcript: URL)
        switch claudeConversation(of: task, agentUUID: uuid) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let found): conversation = found
        }
        let foreground = pty.foregroundProcess(snapshot: snapshot)
        guard pty.cachedAgentState != .working, pty.agentVisibleDialog(foreground: foreground) == nil,
              pty.taskResumeDraft == nil else {
            return .failure(.init("Claude is busy. Send the task online once it waits at its prompt, with nothing typed."))
        }
        return .success(CloudWorker(
            column: column, uuid: uuid, foreground: foreground?.instance, sessionID: conversation.sessionID, transcript: conversation.transcript
        ))
    }

    /// The conversation of `task`'s Claude under `agentUUID`, and its transcript.
    func claudeConversation(of task: WorkspaceState, agentUUID: String) -> Result<(sessionID: String, transcript: URL), CloudTask.Failure> {
        let missing = CloudTask.Failure("Nirux couldn’t find this task’s Claude conversation.")
        guard let record = previousSession(of: task, agentUUID: agentUUID), record.agent == .claude else { return .failure(missing) }
        // Its record learns the transcript at a turn's end: else, where Claude Code writes it.
        let transcript = record.transcriptPath ?? CloudTask.claudeProjectFolder(cwd: record.cwd ?? task.cwd, home: sideEffects.homeDirectory())
            .appendingPathComponent(record.sessionID + ".jsonl").path
        guard FileManager.default.fileExists(atPath: transcript) else { return .failure(missing) }
        return .success((record.sessionID, URL(fileURLWithPath: transcript)))
    }

    /// Asks, naming what leaves the Mac and where, then stops the task's
    /// Claude and hands the task to the server. Its code goes through the
    /// server; a repository too large for it may go through origin instead,
    /// only once the user chose that apart.
    func sendOnline(_ task: WorkspaceState) {
        guard cloudMoves[task.id] == nil else { return showToast("Send Online is already under way for this task.") }
        let client: NiruxCloudClient
        do {
            guard let server = Self.currentCloudServer(), let found = try cloudClient(for: server) else {
                return showToast("Connect a server in Settings › Nirux Cloud first.", tone: .error)
            }
            client = found
        } catch {
            return showToast("The Keychain didn’t give Nirux the server’s token: \(error.localizedDescription)", tone: .error)
        }
        let worker: CloudWorker
        switch cloudWorker(task) {
        case .failure(let refusal): return showToast(refusal.errorDescription ?? "", tone: .error)
        case .success(let found): worker = found
        }
        cloudMoves[task.id] = CloudMove(direction: .sending(client.server), step: "checking the server")
        updateSidebar()
        let (cwd, title, isFolder, limit) = (task.cwd, task.title, task.isFolderTask, sideEffects.cloudArchiveLimit)
        let memory = ProjectMemory.locate(folder: cwd, home: sideEffects.homeDirectory(), environment: ProcessInfo.processInfo.environment).directory
        Task { [self] in
            defer {
                cloudMoves.removeValue(forKey: task.id)
                updateSidebar()
            }
            do {
                try await checkCloudThread(of: task, in: client.handoffTasks(), client: client)
                step(task, "packing its code and conversation")
                let packed = try await Self.detached {
                    try Self.pack(cwd: cwd, isFolder: isFolder, title: title, worker: worker, memory: memory, limit: limit)
                }
                let route: CloudRoute
                if let direct = packed.route {
                    guard confirmSendOnline(task, worker: worker, server: client.server, route: direct) else { return }
                    route = direct
                } else {
                    guard let oversize = packed.oversize else { return }
                    guard let origin = packed.origin else { throw oversize }
                    let branch = CloudSnapshot.branch(title: title, taskID: worker.uuid)
                    guard confirmGitHubRoute(task, worker: worker, server: client.server, origin: origin, branch: branch, oversize: oversize)
                    else { return }
                    route = .hiddenBranch(origin: origin, branch: branch)
                }
                // Why: while the question is up, no heartbeat reads the thread.
                let there = try await client.handoffTasks()
                try await checkCloudThread(of: task, in: there, client: client)
                switch cloudWorker(task) {
                case .failure(let refusal): return showToast("Nothing was sent. \(refusal.errorDescription ?? "")", tone: .error)
                case .success(let current):
                    guard current.column === worker.column, current.foreground == worker.foreground
                    else { return showToast("The task’s Claude moved on meanwhile. Nothing was sent.", tone: .error) }
                }
                let taken = packed.taken
                var online = CloudTask(id: nil, server: client.server, sessionID: worker.sessionID, branch: route.branch,
                                       taken: taken, workerID: worker.uuid, phase: .local, priorTaskIDs: Set(there.map(\.id)), repositoryURL: route.origin)
                try record(online, for: task)
                step(task, "stopping Claude here")
                guard await restartWorker(worker, of: task, running: Self.onlineNotice(client.server)) else {
                    if let original = worker.foreground, worker.column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance == original {
                        try record(nil, for: task)
                    }
                    return showToast("Claude didn’t confirm its stop. Nothing was sent.", tone: .error)
                }
                sessionResume.forgetLaunch(in: worker.column)
                sessionLedger.closeSessions(ofWorker: worker.uuid, at: Date().timeIntervalSince1970)
                do {
                    step(task, route.sending)
                    let parcel = try await Self.detached {
                        let parcel = try Self.parcel(title: title, worker: worker, memory: memory, code: route.code(in: cwd, limit: limit))
                        try CloudTask.checkSize(parcel.task)
                        guard try CloudSnapshot.isUnchanged(since: taken, in: cwd) else { throw CloudSnapshot.changedHere }
                        switch route {
                        case .hiddenBranch(_, let branch): try taken.commit.map { try CloudSnapshot.push($0, to: branch, in: cwd) }
                        case .repository: try CloudSnapshot.keep(taken, sessionID: worker.sessionID, in: cwd)
                        case .folder: break
                        }
                        return parcel
                    }
                    online.memorySent = parcel.sent
                    online.phase = .importing
                    try record(online, for: task)
                    do {
                        online.id = try await client.importTask(parcel.task)
                    } catch let refused as NiruxCloudClient.Failure where refused.saysTheTaskWasNotTaken {
                        online.phase = .local
                        try record(online, for: task)
                        throw refused
                    } catch {
                        step(task, "checking what the server took")
                        online.id = try await Self.resolveImport(online, client: client)
                    }
                    online.phase = nil
                    online.priorTaskIDs = nil
                    try record(online, for: task)
                    showToast("“\(title)” runs on Nirux Cloud now. Resume Here, on its row, brings it back.")
                    followNews(of: online)
                    refreshCloudStatuses()
                } catch {
                    let reason = NiruxCloud.diagnosis(of: error, server: client.server)
                    guard task.cloudTask?.phase == .local else {
                        task.cloudTask?.failure = reason
                        saveState()
                        throw error
                    }
                    let resumed = (try? await restartOwnedTask(task, online: online, column: worker.column, uuid: worker.uuid)) == true
                    if !resumed {
                        task.cloudTask?.failure = reason
                        saveState()
                    }
                    showToast("Couldn’t send the task online: \(reason) "
                        + (resumed ? "It runs here again, as it was." : "Restart Claude, on its row, starts it here again."), tone: .error)
                }
            } catch {
                showToast("Couldn’t send the task online: \(NiruxCloud.diagnosis(of: error, server: client.server))", tone: .error)
            }
        }
    }

    /// Throws while `task`'s thread, among `tasks` of the server, has its session on a machine or a phone's words for Claude: online, it would miss them.
    private func checkCloudThread(of task: WorkspaceState, in tasks: [NiruxCloud.TaskSummary], client: NiruxCloudClient) async throws {
        guard let journal = task.cloudJournal, journal.server == client.server,
              let there = tasks.first(where: { $0.id == journal.line.taskID }) else { return }
        guard there.owner == .mac, there.wanted == .mac else {
            hearDeparture(of: journal.line.key)
            throw CloudTask.Failure("Its session goes on on Nirux Cloud already.")
        }
        let entries = try await client.wholeJournal(there.id)
        guard var journal = cloudJournal(journal.line.key) else { return }
        journal.apply(.read(entries))
        updateCloudJournal(journal)
        // Why: after a launch, the line has no runner until Claude's next turn.
        let runner = journal.line.runner ?? .resuming(entries, at: NiruxCloud.openWaits(entries).map { .init(name: $0) }).runner
        guard runner.toGive.isEmpty, !NiruxCloud.holdsDirectMessage(entries) else {
            throw CloudTask.Failure("A message from Nirux Cloud waits for Claude.")
        }
    }

    /// Asks the server for the task back, waits while its agent stops
    /// there, then puts its conversation and code back here and resumes it.
    /// Each step can be asked again: a failure says why on the row and
    /// keeps the task where it was.
    func resumeHere(_ task: WorkspaceState) {
        guard var online = task.cloudTask else { return showCloudAside(of: task) }
        guard cloudMoves[task.id] == nil else { return showToast("This task is already coming back.") }
        let workerID = cloudWorkerID(of: task, online: online)
        let worker = task.openColumns.first { workerID != nil && $0.agentUUID == workerID }
        guard let column = worker ?? (online.departure == nil ? nil : freeTerminal(of: task, snapshot: ProcessSnapshot())), let uuid = column.agentUUID, !column.isRestartingShell
        else {
            return showToast(online.departure == nil ? "The terminal that sent this task is no longer available."
                : "Open a terminal in this task for its \(online.agent.name), then try again.", tone: .error)
        }
        let place = CloudSettingsPane.name(online.server)
        cloudMoves[task.id] = CloudMove(direction: .returning, step: "asking for it back")
        online.failure = nil
        task.cloudTask?.failure = nil
        updateSidebar()
        let cwd = task.cwd
        let home = sideEffects.homeDirectory()
        let environment = Self.conversationEnvironment(of: online.agent, in: task, worker: uuid)
        Task { [self] in
            defer {
                cloudMoves.removeValue(forKey: task.id)
                updateSidebar()
            }
            do {
                if online.phase == .local {
                    step(task, "restarting \(online.agent.name)")
                    guard try await restartOwnedTask(task, online: online, column: column, uuid: uuid) else {
                        throw CloudTask.Failure("The worker terminal is busy.")
                    }
                    showToast("“\(task.title)” is back here.")
                    return
                }
                guard let client = try cloudClient(for: online.server) else {
                    throw CloudTask.Failure("Connect a token for \(place) in Settings › Nirux Cloud.")
                }
                // Recheck: an unconfirmed send is confirmed, and the task stays online.
                if online.id == nil {
                    step(task, "checking what the server took")
                    online.id = try await Self.resolveImport(online, client: client)
                    online.phase = nil
                    online.priorTaskIDs = nil
                    try record(online, for: task)
                    followNews(of: online)
                    refreshCloudStatuses()
                    return showToast("“\(task.title)” runs on Nirux Cloud: \(place) confirmed it took the task.")
                }
                guard let id = online.id else { throw Self.unconfirmedImport }
                let original = online.taken
                if let departure = online.departure {
                    if let program = program(in: column, snapshot: ProcessSnapshot()) {
                        throw CloudTask.Failure("\(program) runs in this session’s terminal. Stop it, then try again.")
                    }
                    let kept = CloudConversation(agent: online.agent, cwd: cwd, home: home, environment: environment), conversation = online.sessionID
                    try await Self.detached {
                        try CloudAside.requireBranch(of: departure.left.code, in: cwd)
                        try kept.requireClosed(conversation)
                    }
                } else if online.restoreTarget == nil {
                    guard try await Self.detached({ try CloudSnapshot.isUnchanged(since: original, in: cwd) }) else { throw CloudSnapshot.changedHere }
                }
                let asked = try await client.request(id, side: .mac)
                task.cloudTask?.returning = true
                saveState()
                let held = try await waitForHandBack(task, id: id, asked: asked, client: client)
                step(task, "bringing back its conversation and files")
                guard let session = try await client.session(id, side: .mac, asCopy: online.departure != nil) else {
                    throw CloudTask.Failure("The server holds no conversation for this task.")
                }
                if online.departure == nil {
                    guard session.id == online.sessionID else { throw CloudTask.Failure("The server returned a different Claude conversation.") }
                } else {
                    guard let number = held.copy?.number else { throw CloudTask.Failure("The server didn’t say which copy it gave back.") }
                    step(task, "keeping this Mac’s work apart")
                    let (left, title) = (online, task.title)
                    online = try await Self.detached {
                        try left.settingAside(for: session, number: number, title: title, cwd: cwd, home: home, environment: environment)
                    }
                    online.returning = true
                    try record(online, for: task)
                    let kept = online
                    try await Self.detached { try kept.unstage(in: cwd) }
                }
                let restoring = online
                let plan = try await Self.detached { try CloudReturn(session: session, online: restoring, cwd: cwd, home: home, environment: environment) }
                defer { plan.discard() }
                online.restoreTarget = plan.target
                online.returning = true
                try record(online, for: task)
                do {
                    try await Self.detached { try plan.apply() }
                } catch let changed as CloudSnapshot.Failure where online.departure != nil {
                    // Why: what changed here meanwhile is kept apart too, at the next try.
                    online.restoreTarget = nil
                    try record(online, for: task)
                    throw changed
                }
                online.phase = .local
                online.returning = false
                if online.departure != nil, let copy = held.copy { task.cloudJournal?.copy = .init(number: copy.number, left: plan.left) }
                try record(online, for: task)
                step(task, "restarting \(online.agent.name)")
                guard try await restartOwnedTask(task, online: online, column: column, uuid: uuid) else {
                    throw CloudTask.Failure("The worker terminal is busy.")
                }
                showToast("“\(task.title)” is back here.")
            } catch {
                let reason = NiruxCloud.diagnosis(of: error, server: online.server)
                task.cloudTask?.returning = false
                task.cloudTask?.failure = reason
                if let departure = online.departure, Self.isGone(error) {
                    // Why: this Mac has all it needs to go on, as a session the server doesn't know.
                    task.cloudTask?.phase = .local
                    task.cloudTask?.sessionID = departure.conversation ?? departure.left.local
                    task.cloudJournal = nil
                }
                saveState()
                showToast("Couldn’t bring the task back: \(reason)", tone: .error)
            }
        }
    }

    private static let goneTask = CloudTask.Failure("The server no longer has this task.")

    private static func isGone(_ error: Error) -> Bool {
        if case NiruxCloudClient.Failure.answered(status: 404, _?) = error { return true }
        return error as? CloudTask.Failure == goneTask
    }

    /// Waits until the server hands the task over, saying on the row what
    /// its runner does meanwhile; past `CloudReturnWait`'s bounds it gives
    /// up and says why (asking again is safe).
    /// `asked`: the journal entry that asked for it.
    private func waitForHandBack(_ task: WorkspaceState, id: String, asked: Int, client: NiruxCloudClient) async throws -> NiruxCloud.TaskSummary {
        let start = Date(), agent = task.cloudTask?.agent ?? .claude
        var seen: (status: String?, since: Date)?
        while true {
            guard let held = try await client.handoffTasks().first(where: { $0.id == id }) else {
                throw Self.goneTask
            }
            cloudStatuses[id] = held
            if held.owner == .mac { return held }
            guard held.wanted == .mac else {
                guard let entries = try? await client.wholeJournal(id, after: asked) else {
                    throw CloudTask.Failure("It stays on the server, and why couldn’t be read.")
                }
                let reasons = entries.compactMap { if case .handBackFailed(let reason) = $0.data { reason } else { nil } }
                throw CloudTask.Failure(reasons.last ?? "It was asked to stay on the server meanwhile.")
            }
            let now = Date()
            if seen == nil || seen?.status != held.status { seen = (held.status, now) }
            let unchanged = now.timeIntervalSince(seen?.since ?? now)
            if let reason = CloudReturnWait.verdict(status: held.status, of: agent, waited: now.timeIntervalSince(start), unchanged: unchanged) {
                throw CloudTask.Failure(reason)
            }
            step(task, CloudReturnWait.step(status: held.status, of: agent))
            try await Task.sleep(for: .seconds(3))
        }
    }

    /// Asks each server holding a task what its agent does there, for the
    /// rows; nothing while no task is online.
    func refreshCloudStatuses() {
        let servers = Set(workspaces.compactMap { $0.cloudTask?.id == nil ? nil : $0.cloudTask?.server })
        guard !cloudStatusesRefreshing else { return }
        guard !servers.isEmpty else {
            cloudWatches.removeAll()
            return
        }
        cloudStatusesRefreshing = true
        Task { [self] in
            defer {
                cloudStatusesRefreshing = false
                updateSidebar()
                refreshIfCloudChanged()
            }
            var running: [OnlineJournal] = []
            for server in servers {
                let held = workspaces.compactMap { $0.cloudTask?.server == server ? $0.cloudTask?.id : nil }
                guard let client = try? cloudClient(for: server), let tasks = try? await client.handoffTasks() else {
                    held.forEach { cloudStatuses.removeValue(forKey: $0) }
                    continue
                }
                for id in held {
                    let summary = tasks.first { $0.id == id }
                    cloudStatuses[id] = summary
                    if summary?.owner == .cloud, summary?.wanted == .cloud { running.append((id, server, client)) }
                }
            }
            readNews(running)
        }
    }

    /// One reading of the journals at a time, apart from the statuses: a
    /// reading still going when the next refresh comes is left to finish.
    private func readNews(_ running: [OnlineJournal]) {
        guard !running.isEmpty else {
            cloudWatches.removeAll()
            return
        }
        guard !cloudNewsReading else {
            cloudLivePending = true
            return
        }
        cloudNewsReading = true
        Task { [self] in
            defer {
                cloudNewsReading = false
                refreshIfCloudChanged()
            }
            for task in running {
                await readNews(of: task.id, on: task.server, client: task.client)
                await updateOnlineRole(of: task.id, on: task.server, client: task.client)
            }
            reconcileCloudWatches(running.filter { cloudStatuses[$0.id]?.wanted == .cloud && cloudStatuses[$0.id]?.owner == .cloud })
        }
    }

    private func updateOnlineRole(of id: String, on server: URL, client: NiruxCloudClient) async {
        guard let task = workspaces.first(where: { $0.cloudTask?.server == server && $0.cloudTask?.id == id }),
              !task.isLead, let summary = cloudStatuses[id], summary.owner == .cloud, summary.wanted == .cloud,
              cloudJournalCenter.showsAllSpaces || showsTasksInCloud(inSpace: task.profileID) == true,
              speaksMacTasks(server, client: client, now: Date()),
              (cloudJournalCenter.protocols[server] ?? 0) >= NiruxCloud.Role.firstProtocol else { return }
        let role = Self.cloudRole(of: task)
        if summary.role != role {
            _ = try? await client.append(.role(role), to: id, key: UUID())
        }
        if let space = cloudSpace(of: task), summary.space != space {
            _ = try? await client.append(.space(space), to: id, key: UUID())
        }
    }

    /// A task sent online now: every wait of its journal is news, from the first.
    private func followNews(of online: CloudTask) {
        if let id = online.id { cloudJournalRead[id] = NiruxCloud.Reading(seq: 0) }
    }

    /// Tells, in order, the waits a task online opened since the last
    /// reading of its journal and still leaves open. A task found online at
    /// launch is first read to its end: what came before is no news.
    private func readNews(of id: String, on server: URL, client: NiruxCloudClient) async {
        guard !cloudNewsTelling.contains(id) else { return }
        let last = cloudJournalRead[id]
        guard let read = try? await client.wholeJournal(id, after: last?.seq ?? 0) else { return }
        let next = (last ?? NiruxCloud.Reading(seq: 0)).next(read)
        guard last != nil, !next.news.isEmpty else {
            cloudJournalRead[id] = next.reading
            return
        }
        cloudNewsTelling.insert(id)
        Task {
            defer { cloudNewsTelling.remove(id) }
            // Why: should the server keep the task, the next reading finds the wait again.
            for news in next.news { guard await tell(news, of: id, on: server) else { return } }
            cloudJournalRead[id] = next.reading
            // Why: no reading was made meanwhile.
            cloudLivePending = true
            refreshIfCloudChanged()
        }
    }

    /// A banner, as for a task here, naming the task and nothing its agent
    /// said; none while Nirux is in front. With "Alert only when Claude asks
    /// something", Sonnet reads the turn's last message first, as here.
    /// False once the task is coming back: no banner either.
    private func tell(_ news: NiruxCloud.News, of id: String, on server: URL) async -> Bool {
        guard !NSApp.isActive else { return true }
        let reason: AgentAttentionReason? = switch news {
        case .asksPermission: .permission(tool: nil, summary: nil)
        case .turnEnded(let message): await turnEndReason(message)
        }
        guard let reason, let task = workspaces.first(where: { $0.cloudTask?.id == id && $0.cloudTask?.server == server }) else { return true }
        // Why: a return a quit cut stays marked, while the agent may go on there.
        guard task.cloudTask?.returning == false || cloudMoves[task.id] == nil else { return false }
        NiruxNotifier.shared.postAgentAttention(
            workspaceID: task.id, workspaceTitle: task.title, columnIndex: nil,
            processName: "\(task.cloudTask?.agent.rawValue ?? "") on \(CloudSettingsPane.name(server))", reason: reason
        )
        return true
    }

    /// Nil when Sonnet reads no question in the turn's last message. A turn
    /// it can't read alerts, as one that ends on a question line asks.
    private func turnEndReason(_ message: String?) async -> AgentAttentionReason? {
        guard let classifier = AgentHookCenter.shared.turnEndClassifier,
              let message = message.flatMap({ TurnEndText.excerpt($0) })
        else { return .turnFinished }
        return switch await classifier.classify(message) {
        case .asks: .askedInReply(nil)
        case .done: nil
        case .unknown: TurnEndText.questionLine(of: message) == nil ? .turnFinished : .askedInReply(nil)
        }
    }

    // MARK: - A session a machine went on with

    /// Stops `task`'s agent: its session goes on on the server, from a copy this Mac left there. A heartbeat tries again what
    /// couldn't be done yet.
    func followDeparture(of task: WorkspaceState, snapshot: ProcessSnapshot) {
        guard !cloudHolds(task), !resumingTasks.contains(task.id), !task.isInactive,
              let journal = task.cloudJournal, let agent = CodingAgent(rawValue: journal.agent.rawValue), let left = journal.copy.oldest else { return }
        var online = CloudTask(
            id: journal.line.taskID, server: journal.server, sessionID: left.local, branch: nil, taken: left.code, memorySent: left.notes,
            copiedAgent: agent, departure: .init(left: left)
        )
        let key = journal.line.key, ran = cloudWorkerID(of: task, online: online)
        let running = [cloudAgent(in: task, snapshot: snapshot)?.column, task.openColumns.first { $0.agentUUID == ran }] + task.openColumns
        let column = running.compactMap(\.self).first { $0.agentUUID != nil && $0.runningOrDeferredAgent(snapshot: snapshot) == agent }
            ?? freeTerminal(of: task, first: ran, snapshot: snapshot)
        guard column?.isRestartingShell != true else { return }
        let front = column?.pty?.foregroundProcess(snapshot: snapshot), typed = column?.pty?.taskResumeDraft
        // Why: whatever else runs in that terminal is the user's.
        let worker = column.flatMap { column in
            column.runningOrDeferredAgent(snapshot: snapshot) == agent ? column.agentUUID.map { uuid in
                CloudWorker(column: column, uuid: uuid, foreground: front?.instance, sessionID: online.sessionID, transcript: URL(fileURLWithPath: "/"))
            } : nil
        }
        // Why: so are words at its prompt; keys that left none are not, which only Claude's prompt tells.
        guard worker == nil || typed == nil || agent == .claude && front.map({ column?.pty?.promptShows(nil, of: $0) == true }) == true else {
            cloudJournalCenter.copies.typed.insert(key)
            return
        }
        online.workerID = column?.agentUUID
        // Why: a terminal where nothing runs may have held another session, long ago.
        let ids = [worker?.uuid, ran].compactMap(\.self)
        if agent == .claude {
            let conversations = ids.compactMap { try? claudeConversation(of: task, agentUUID: $0).get() }
            online.departure?.conversation = conversations.first?.sessionID
            online.departure?.folder = (conversations.first { $0.sessionID == online.sessionID } ?? conversations.first)?
                .transcript.deletingLastPathComponent().path
        } else {
            online.departure?.conversation = column.flatMap { conversation(of: $0, foreground: front) }
                ?? ids.lazy.compactMap { self.previousSession(of: task, agentUUID: $0, agent: agent)?.sessionID }.first
        }
        func tellFailure(_ error: Error) {
            tell("\(key) stop", of: key, in: task, "Nirux couldn’t stop “\(task.title)” here: \(error.localizedDescription)")
        }
        do {
            // Why: in one save, or a quit now would leave the session a line that never speaks again; before the move shows, or a
            // heartbeat in between would retire the journal.
            task.cloudJournal = journal.handedOver
            try record(online, for: task)
        } catch {
            return tellFailure(error)
        }
        cloudMoves[task.id] = CloudMove(direction: .sending(journal.server), step: "stopping \(agent.name) here")
        updateSidebar()
        Task { [self] in
            defer {
                cloudMoves.removeValue(forKey: task.id)
                updateSidebar()
            }
            do {
                if let worker {
                    guard await restartWorker(worker, of: task, running: Self.onlineNotice(journal.server), pastKeys: typed) else {
                        return try record(nil, for: task)
                    }
                    sessionResume.forgetLaunch(in: worker.column)
                    sessionLedger.closeSessions(ofWorker: worker.uuid, at: Date().timeIntervalSince1970)
                }
                leaveCloudLine(key)
                saveState()
                tell("\(key) \(journal.copy.number)", of: key, in: task,
                     "“\(task.title)” goes on on Nirux Cloud: its \(agent.name) stopped here. Resume Here, on its row, brings it back.")
                refreshCloudStatuses()
            } catch {
                tellFailure(error)
            }
        }
    }

    /// One where no agent runs or waits to resume: `first` when it is.
    private func freeTerminal(of task: WorkspaceState, first: String? = nil, snapshot: ProcessSnapshot) -> ColumnState? {
        let free = task.openColumns.filter { $0.agentUUID != nil && $0.pty != nil && $0.runningOrDeferredAgent(snapshot: snapshot) == nil }
        return free.first { $0.agentUUID == first } ?? free.first
    }

    /// What runs in front of `column`'s shell, or waits to resume there.
    private func program(in column: ColumnState, snapshot: ProcessSnapshot) -> String? {
        column.runningOrDeferredAgent(snapshot: snapshot)?.productName ?? column.pty.flatMap { pty in pty.foregroundProcess(snapshot: snapshot).flatMap { $0.instance.pid == pty.shellPID ? nil : $0.name } }
    }

    /// While words typed here keep the agent of a session that went on elsewhere.
    func cloudCopyLine(_ task: WorkspaceState) -> SidebarCloudLine? {
        guard let journal = task.cloudJournal, cloudJournalCenter.copies.typed.contains(journal.line.key) else { return nil }
        return SidebarCloudLine(
            mark: .needsYou, place: CloudSettingsPane.name(journal.server), headline: "Goes on on Nirux Cloud",
            // Why: whether another agent's prompt is empty again, once typed in, can't be read.
            detail: journal.agent == .claude ? "Claude stops here once its prompt is empty"
                : "Quit \(CodingAgent(rawValue: journal.agent.rawValue)?.name ?? "its agent") here: words may be at its prompt", tone: .needsYou
        )
    }

    /// Until the user saw where what this Mac did meanwhile is.
    func cloudAsideLine(_ task: WorkspaceState) -> SidebarCloudLine? {
        guard !task.cloudAside.isEmpty else { return nil }
        return SidebarCloudLine(mark: .idle, place: "this Mac", headline: "Back here", detail: "this Mac’s own work is kept apart", action: "Show It…")
    }

    private func showCloudAside(of task: WorkspaceState) {
        guard !task.cloudAside.isEmpty else { return }
        let home = sideEffects.homeDirectory()
        let code = task.cloudAside.code.map { $0.hasPrefix("/") ? "Its files: the folder \($0.tildePath(home: home))" : "Its code: the branch \($0)" }
        let kept = (code + task.cloudAside.commands.map { "Its conversation: \($0)" }).joined(separator: "\n")
        let alert = NSAlert()
        alert.messageText = "This Mac’s own work in “\(task.title)” is kept apart"
        alert.informativeText = "The session goes on from the work done on Nirux Cloud. What this Mac did meanwhile:\n\n" + kept
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Copy")
        if runModal(alert) == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(kept, forType: .string)
        }
        task.cloudAside = CloudAside()
        saveState()
        updateSidebar()
    }

    // MARK: - Steps

    /// Names what leaves the Mac, how big, and where, before anything does.
    private func confirmSendOnline(_ task: WorkspaceState, worker: CloudWorker, server: URL, route: CloudRoute) -> Bool {
        let place = CloudSettingsPane.name(server)
        let code: String
        switch route {
        case .folder(let bytes):
            code = "Its folder, \(task.cwd.tildePath(home: sideEffects.homeDirectory())): every file but those a .gitignore "
                + "leaves out, as an archive (\(Self.bytes(bytes))), to \(place)."
        case .repository(let archive, let depth):
            let history = switch depth {
            case nil: "its whole history"
            case 1?: "its last commit"
            case let depth?: "its newest \(depth) commits"
            }
            code = "Its code: the branch with \(history), and every change git doesn’t ignore, left uncommitted, as an archive "
                + "(\(Self.bytes(archive.count))) to \(place). Nothing goes to GitHub or origin, and what git ignores (.env, build "
                + "output) stays here."
        case .hiddenBranch:
            return false
        }
        let alert = NSAlert()
        alert.messageText = "Send “\(task.title)” online?"
        alert.informativeText = [code, conversationLine(worker, place: place), Self.onlineLine].joined(separator: "\n\n")
        alert.addButton(withTitle: "Send Online")
        alert.addButton(withTitle: "Cancel")
        return runModal(alert) == .alertFirstButtonReturn
    }

    /// A repository too large for the server can go through origin: asked
    /// apart, naming the destination and what is pushed there.
    private func confirmGitHubRoute(
        _ task: WorkspaceState, worker: CloudWorker, server: URL, origin: String, branch: String, oversize: CloudSnapshot.Oversize
    ) -> Bool {
        let place = CloudSettingsPane.name(server)
        let alert = NSAlert()
        alert.messageText = "Send “\(task.title)” through origin?"
        alert.informativeText = [
            "Its code is too large for \(place): \(oversize.sizes). It can go through origin instead.",
            "Pushed to \(origin), as the hidden branch \(branch): the commits not on origin yet, and every change git doesn’t ignore "
                + "as one more commit. Anyone who can read that repository can read the branch, and workflows that run on any push "
                + "start for it. Nirux deletes it once the task is back.",
            "The server clones it from there: for a private repository it needs a GitHub token (NIRUX_GIT_TOKEN on the server).",
            conversationLine(worker, place: place),
            Self.onlineLine
        ].joined(separator: "\n\n")
        alert.addButton(withTitle: "Push and Send Online")
        alert.addButton(withTitle: "Cancel")
        return runModal(alert) == .alertFirstButtonReturn
    }

    private func conversationLine(_ worker: CloudWorker, place: String) -> String {
        let size = Self.bytes((try? worker.transcript.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        return "Its Claude conversation (\(size)) and Claude’s memory notes for this project, to \(place)."
    }

    private static let onlineLine = "Claude stops here and goes on on the server. Resume Here, on the task’s row, brings it back."

    nonisolated static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    /// The snapshot and its route, measured as it will be sent, before
    /// anything is asked or stopped.
    nonisolated private static func pack(
        cwd: String, isFolder: Bool, title: String, worker: CloudWorker, memory: URL, limit: Int
    ) throws -> CloudPack {
        let folder = URL(fileURLWithPath: cwd)
        if isFolder {
            let taken = try CloudSnapshot.takeFolder(folder)
            let archive = try CloudSnapshot.archive(folder)
            try CloudTask.checkSize(parcel(title: title, worker: worker, memory: memory, code: .archive(CloudSnapshot.encoded(archive, limit: limit))).task)
            return CloudPack(taken: taken, route: .folder(bytes: archive.count))
        }
        let taken = try CloudSnapshot.take(in: cwd)
        do {
            let (archive, depth) = try CloudSnapshot.repositoryArchive(taken, in: cwd, limit: limit)
            try CloudTask.checkSize(parcel(title: title, worker: worker, memory: memory, code: .archive(archive.base64EncodedString())).task)
            return CloudPack(taken: taken, route: .repository(archive: archive, depth: depth))
        } catch let oversize as CloudSnapshot.Oversize {
            return CloudPack(taken: taken, route: nil, oversize: oversize, origin: try? CloudSnapshot.originURL(in: cwd))
        }
    }

    /// Where a parcel's code goes: in it, or on a branch the server clones.
    enum ParcelCode {
        case archive(String)
        case repository(url: String, branch: String)
    }

    /// What goes to the server, and each note's digest as it went.
    nonisolated private static func parcel(
        title: String, worker: CloudWorker, memory: URL, code: ParcelCode
    ) throws -> (task: NiruxCloud.ImportTask, sent: [String: String]) {
        let notes = CloudTask.notes(in: memory)
        let (archive, workspace): (String?, NiruxCloud.Workspace) = switch code {
        case .archive(let archive): (archive, .folder)
        case .repository(let url, let branch): (nil, .repository(url: url, branch: branch))
        }
        let session = NiruxCloud.Session(
            id: worker.sessionID, transcript: try String(contentsOf: worker.transcript, encoding: .utf8), memory: notes, archive: archive
        )
        return (NiruxCloud.ImportTask(title: title, workspace: workspace, session: session), notes.mapValues(CloudTask.digest))
    }

    private static let unconfirmedImport = CloudTask.Failure(
        "The server hasn’t confirmed this import, so Claude stays stopped here. Recheck once the server can confirm the conversation."
    )

    private static func resolveImport(_ online: CloudTask, client: NiruxCloudClient) async throws -> String {
        guard let prior = online.priorTaskIDs else { throw unconfirmedImport }
        var matches: [String] = []
        for task in try await client.handoffTasks() where !prior.contains(task.id) {
            if try await client.importedSession(task.id) == online.sessionID { matches.append(task.id) }
        }
        guard matches.count == 1 else { throw unconfirmedImport }
        return matches[0]
    }

    private func restartOwnedTask(_ task: WorkspaceState, online: CloudTask, column: ColumnState, uuid: String) async throws -> Bool {
        // Why: a conversation this Mac already had, as when the server lost the session, goes on from no other.
        let previous = online.departure.flatMap { $0.conversation == online.sessionID ? nil : $0.left.local }
        let resumed = await resumeLocally(task, agent: online.agent, column: column, uuid: uuid, sessionID: online.sessionID, after: previous)
        guard resumed else { return false }
        // Clear ownership and retain the deletion lease in the same durable write.
        if let cleanup = CloudBranchCleanup(task: online, cwd: task.cwd), !pendingCloudCleanups.contains(cleanup) {
            pendingCloudCleanups.append(cleanup)
        }
        if let aside = online.departure?.aside { task.cloudAside.add(aside) }
        // Why: a session the server lost reopens the conversation an earlier try had set apart.
        task.cloudAside.conversations.removeAll { $0 == online.sessionID }
        try record(nil, for: task)
        retryCloudCleanups()
        if online.transport == .repository {
            let (sessionID, cwd) = (online.sessionID, task.cwd)
            Self.offMain({ CloudSnapshot.release(sessionID: sessionID, in: cwd) }) { _ in }
        }
        return true
    }

    func retryCloudCleanups() {
        guard !cloudCleanupRunning, !pendingCloudCleanups.isEmpty else { return }
        cloudCleanupRunning = true
        let batch = pendingCloudCleanups
        Self.offMain({
            batch.filter { (try? $0.removeBranch()) != nil }
        }) { [weak self] removed in
            guard let self else { return }
            cloudCleanupRunning = false
            if !removed.isEmpty {
                pendingCloudCleanups.removeAll { removed.contains($0) }
                saveState()
            }
        }
    }

    /// `agent` resumes `sessionID` in the worker's terminal; false when it
    /// couldn't start there. `previous`: the conversation it goes on from.
    private func resumeLocally(
        _ task: WorkspaceState, agent: CodingAgent, column: ColumnState, uuid: String, sessionID: String, after previous: String?
    ) async -> Bool {
        let known = [sessionID, previous].compactMap { id in id.flatMap { sessionLedger.session(agent: agent, sessionID: $0) } }
        let model = known.compactMap(\.agentModel).first
        guard let launch = Self.launch(of: agent, resume: .session(sessionID), model: model, in: task) else { return false }
        let command = freshAgentCommand(launch, in: task, column: column, launchDirectory: task.cwd, worktreeBranch: task.gitBranch)
        let foreground = column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance
        guard let pty = column.pty, foreground == nil || foreground?.pid == pty.shellPID else { return false }
        guard await restartWorker(
            CloudWorker(column: column, uuid: uuid, foreground: foreground, sessionID: sessionID, transcript: URL(fileURLWithPath: "/")),
            of: task, running: command, starting: true
        ) else { return false }
        prepareSessionResume(launch, in: column)
        column.follow(agent, startedBy: command, sessionID: sessionID)
        if let previous, previous != sessionID { followCodexThread(previous, to: sessionID) }
        // Why: Claude says its session as it starts; Codex only once a turn ran, and a machine may take the session again before.
        if agent != .claude, var record = known.first {
            let now = Date().timeIntervalSince1970
            if record.sessionID != sessionID { (record.sessionID, record.transcriptPath) = (sessionID, nil) }
            (record.workspaceID, record.workspaceTitle) = (task.id, task.title)
            (record.agentUUID, record.columnIndex) = (uuid, task.columns.firstIndex { $0 === column })
            (record.agentModel, record.lastActivityAt, record.endedAt) = (model, now, now)
            sessionLedger.noteReopened(record, spaceID: task.profileID)
        }
        return true
    }

    /// Restarts the worker's terminal with `command`, unless something was
    /// typed into it meanwhile; true once no agent runs in it any more, or,
    /// `starting`, once `command` starts: nothing else may still run there. `pastKeys`: the last keys known to have left no words.
    private func restartWorker(
        _ worker: CloudWorker, of task: WorkspaceState, running command: String, starting: Bool = false, pastKeys: TimeInterval? = nil
    ) async -> Bool {
        guard !worker.column.isRestartingShell, !worker.column.isClosing else { return false }
        return await withCheckedContinuation { continuation in
            let answer = CloudAnswer(continuation)
            sideEffects.restartTaskTerminal(worker.column, command, {
                guard task.openColumns.contains(where: { $0 === worker.column }), worker.column.agentUUID == worker.uuid,
                      !task.isClosing, !worker.column.isClosing,
                      let pty = worker.column.pty, pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance == worker.foreground,
                      pty.taskResumeDraft.map({ $0 == pastKeys }) ?? true
                else { return answer.give(false) }
                worker.column.setLaunch(directory: task.cwd, environment: task.terminalEnvironment(agentUUID: worker.uuid))
                return true
            }) { stillRunning in
                answer.give(starting ? stillRunning.isEmpty : !stillRunning.contains { CodingAgent(launchable: $0) != nil })
            }
            // Refused before asking anything (no terminal).
            if !worker.column.isRestartingShell { answer.give(false) }
        }
    }

    static func onlineNotice(_ server: URL) -> String {
        "printf '%s\\n' " + "This task runs on Nirux Cloud (\(CloudSettingsPane.name(server))). Resume Here brings it back.".shellQuoted
    }

    /// The variables that say where `agent`, in `task`'s terminal `worker`, keeps its conversations.
    static func conversationEnvironment(of agent: CodingAgent, in task: WorkspaceState, worker: String) -> [String: String] {
        // Why: Codex reads them where this terminal's variables say. Claude's notes go back to the folder they left from.
        ProcessInfo.processInfo.environment.merging(agent == .codex ? task.terminalEnvironment(agentUUID: worker) : [:]) { _, launch in launch }
    }

    nonisolated static func detached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(operation: work).value
    }
}

/// Answers a continuation once, whichever callback comes first.
@MainActor
private final class CloudAnswer {
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func give(_ value: Bool) -> Bool {
        continuation?.resume(returning: value)
        continuation = nil
        return value
    }
}

extension NiruxShellView.CloudRoute {
    var branch: String? {
        if case .hiddenBranch(_, let branch) = self { return branch }
        return nil
    }

    /// The repository the server clones, on the GitHub route.
    var origin: String? {
        if case .hiddenBranch(let origin, _) = self { return origin }
        return nil
    }

    /// The step the row says while it goes.
    var sending: String {
        switch self {
        case .folder(let bytes): "sending \(NiruxShellView.bytes(bytes))"
        case .repository(let archive, _): "sending \(NiruxShellView.bytes(archive.count))"
        case .hiddenBranch: "pushing to origin, then sending"
        }
    }

    /// Its code in the parcel; a folder's archive is made again, under the same limit.
    func code(in cwd: String, limit: Int) throws -> NiruxShellView.ParcelCode {
        switch self {
        case .folder: .archive(try CloudSnapshot.encoded(CloudSnapshot.archive(URL(fileURLWithPath: cwd)), limit: limit))
        case .repository(let archive, _): .archive(archive.base64EncodedString())
        case .hiddenBranch(let origin, let branch): .repository(url: origin, branch: branch)
        }
    }
}
