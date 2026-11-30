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

    enum CloudMove {
        case sending(URL), returning

        var sendingTo: URL? {
            if case .sending(let server) = self { return server }
            return nil
        }
    }

    func cloudHolds(_ task: WorkspaceState) -> Bool {
        task.cloudTask != nil || cloudMoves[task.id] != nil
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
    }

    static let cloudWait: TimeInterval = 600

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

    /// What the task's row says while Nirux Cloud has it, or it moves.
    func cloudLine(_ task: WorkspaceState) -> String? {
        if let move = cloudMoves[task.id] { return move.sendingTo != nil ? "Going online…" : "Coming back…" }
        guard let online = task.cloudTask else { return nil }
        if online.phase == .importing { return "Awaiting cloud reply" }
        if online.phase == .local { return "Resume Here to restart" }
        return online.returning ? "Coming back…" : "Online on Nirux Cloud"
    }

    /// Why `task` can't go online now; else its worker, at its prompt:
    /// no turn running, no dialog open, nothing typed.
    func cloudWorker(_ task: WorkspaceState) -> Result<CloudWorker, CloudTask.Failure> {
        if task.cloudTask != nil { return .failure(.init("This task is already online.")) }
        guard !resumingTasks.contains(task.id), !task.isClosing, !task.isInactive, workspaces.contains(where: { $0 === task }) else {
            return .failure(.init("The task is closing or switching CLI."))
        }
        let snapshot = ProcessSnapshot()
        guard let column = taskWorker(task, snapshot: snapshot), column.missionAgent(snapshot: snapshot) == .claude,
              let uuid = column.agentUUID, let pty = column.pty, !column.isClosing, !column.isRestartingShell
        else { return .failure(.init("Send Online takes a task whose worker is Claude Code.")) }
        // Its record learns the transcript at a turn's end: else, where Claude Code writes it.
        guard let record = previousSession(of: task, agentUUID: uuid), record.agent == .claude else {
            return .failure(.init("Nirux couldn’t find this task’s Claude conversation."))
        }
        let transcript = record.transcriptPath ?? CloudTask.claudeProjectFolder(cwd: record.cwd ?? task.cwd, home: sideEffects.homeDirectory())
            .appendingPathComponent(record.sessionID + ".jsonl").path
        guard FileManager.default.fileExists(atPath: transcript) else {
            return .failure(.init("Nirux couldn’t find this task’s Claude conversation."))
        }
        let foreground = pty.foregroundProcess(snapshot: snapshot)
        guard pty.cachedAgentState != .working, pty.agentVisibleDialog(foreground: foreground) == nil,
              pty.taskResumeDraft(foreground: foreground?.instance) == nil else {
            return .failure(.init("Claude is busy. Send the task online once it waits at its prompt, with nothing typed."))
        }
        return .success(CloudWorker(
            column: column, uuid: uuid, foreground: foreground?.instance, sessionID: record.sessionID,
            transcript: URL(fileURLWithPath: transcript)
        ))
    }

    /// Asks, naming what leaves the Mac and where, then stops the task's
    /// Claude and hands the task to the server.
    func sendOnline(_ task: WorkspaceState) {
        guard cloudMoves[task.id] == nil else { return showToast("This task is already on its way.") }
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
        cloudMoves[task.id] = .sending(client.server)
        let (cwd, title, isFolder) = (task.cwd, task.title, task.isFolderTask)
        let memory = ProjectMemory.locate(folder: cwd, home: sideEffects.homeDirectory(), environment: ProcessInfo.processInfo.environment).directory
        Task { [self] in
            defer {
                cloudMoves.removeValue(forKey: task.id)
                updateSidebar()
            }
            do {
                let known = Set(try await client.handoffTasks().map(\.id))
                let origin = isFolder ? nil : try await Self.detached { try CloudSnapshot.originURL(in: cwd) }
                let (archived, taken) = try await Self.detached {
                    let taken = try isFolder ? CloudSnapshot.takeFolder(URL(fileURLWithPath: cwd)) : CloudSnapshot.take(in: cwd)
                    let parcel = try Self.parcel(title: title, cwd: cwd, origin: origin, worker: worker, memory: memory)
                    try CloudTask.checkSize(parcel.task)
                    return (parcel.task.session.archive.map { $0.utf8.count / 4 * 3 }, taken)
                }
                guard confirmSendOnline(task, worker: worker, server: client.server, origin: origin, archived: archived) else { return }
                guard case .success(let current) = cloudWorker(task), current.column === worker.column, current.foreground == worker.foreground
                else { return showToast("The task’s Claude moved on meanwhile. Nothing was sent.", tone: .error) }
                let branch = origin.map { _ in CloudSnapshot.branch(title: title, taskID: worker.uuid) }
                var online = CloudTask(id: nil, server: client.server, sessionID: worker.sessionID, branch: branch,
                                       taken: taken, workerID: worker.uuid, phase: .local, priorTaskIDs: known, repositoryURL: origin)
                try record(online, for: task)
                guard await restartWorker(worker, of: task, running: Self.onlineNotice(client.server)) else {
                    if let original = worker.foreground, worker.column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance == original {
                        try record(nil, for: task)
                    }
                    return showToast("Claude didn’t confirm its stop. Nothing was sent.", tone: .error)
                }
                sessionResume.forgetLaunch(in: worker.column)
                sessionLedger.closeSessions(ofWorker: worker.uuid, at: Date().timeIntervalSince1970)
                do {
                    let parcel = try await Self.detached {
                        let parcel = try Self.parcel(title: title, cwd: cwd, origin: origin, worker: worker, memory: memory)
                        try CloudTask.checkSize(parcel.task)
                        guard try CloudSnapshot.isUnchanged(since: taken, in: cwd) else { throw CloudSnapshot.changedHere }
                        if let branch, let commit = taken.commit { try CloudSnapshot.push(commit, to: branch, in: cwd) }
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
                        online.id = try await Self.resolveImport(online, client: client)
                    }
                    online.phase = nil
                    online.priorTaskIDs = nil
                    try record(online, for: task)
                    showToast("“\(title)” runs on Nirux Cloud now. Resume Here brings it back.")
                } catch {
                    guard task.cloudTask?.phase == .local else { throw error }
                    let resumed = try await restartOwnedTask(task, online: online, column: worker.column, uuid: worker.uuid)
                    showToast("Couldn’t send the task online: \(error.localizedDescription) "
                        + (resumed ? "It runs here again, as it was." : "Try Resume Here again."), tone: .error)
                }
            } catch {
                showToast("Couldn’t send the task online: \(error.localizedDescription)", tone: .error)
            }
        }
    }

    /// Asks the server for the task back, waits while its Claude stops
    /// there, then puts its conversation and code back here and resumes it.
    func resumeHere(_ task: WorkspaceState) {
        guard var online = task.cloudTask else { return }
        guard cloudMoves[task.id] == nil else { return showToast("This task is already coming back.") }
        let workerID = online.workerID ?? sessionLedger.sessions(inSpace: task.profileID)
            .first { $0.workspaceID == task.id && $0.sessionID == online.sessionID }?.agentUUID
        let candidates = task.openColumns.filter { $0.agentUUID == workerID }
        guard let uuid = workerID, candidates.count == 1, let column = candidates.first, !column.isRestartingShell else { return showToast("The terminal that sent this task is no longer available.", tone: .error) }
        cloudMoves[task.id] = .returning
        let cwd = task.cwd
        let home = sideEffects.homeDirectory()
        Task { [self] in
            defer {
                cloudMoves.removeValue(forKey: task.id)
                updateSidebar()
            }
            do {
                if online.phase == .local {
                    guard try await restartOwnedTask(task, online: online, column: column, uuid: uuid) else {
                        throw CloudTask.Failure("The worker terminal is busy.")
                    }
                    showToast("“\(task.title)” is back here.")
                    return
                }
                guard let client = try cloudClient(for: online.server) else {
                    throw CloudTask.Failure("Connect a token for \(CloudSettingsPane.name(online.server)) in Settings › Nirux Cloud.")
                }
                if online.id == nil {
                    online.id = try await Self.resolveImport(online, client: client)
                    online.phase = nil
                    online.priorTaskIDs = nil
                    try record(online, for: task)
                }
                guard let id = online.id else { throw Self.unconfirmedImport }
                let original = online.taken
                if online.restoreTarget == nil {
                    guard try await Self.detached({ try CloudSnapshot.isUnchanged(since: original, in: cwd) }) else { throw CloudSnapshot.changedHere }
                }
                try await client.request(id, side: .mac)
                task.cloudTask?.returning = true
                saveState()
                updateSidebar()
                let deadline = Date().addingTimeInterval(Self.cloudWait)
                while true {
                    guard let held = try await client.handoffTasks().first(where: { $0.id == id }) else {
                        throw CloudTask.Failure("The server no longer has this task.")
                    }
                    if held.owner == .mac { break }
                    guard Date() < deadline else { throw CloudTask.Failure("Claude didn’t stop on the server within 10 minutes.") }
                    try await Task.sleep(for: .seconds(3))
                }
                guard let session = try await client.session(id, side: .mac) else {
                    throw CloudTask.Failure("The server holds no conversation for this task.")
                }
                guard session.id == online.sessionID else { throw CloudTask.Failure("The server returned a different Claude conversation.") }
                let restoring = online
                let plan = try await Self.detached { try CloudReturn(session: session, online: restoring, cwd: cwd, home: home) }
                defer { plan.discard() }
                online.restoreTarget = plan.target
                online.returning = true
                try record(online, for: task)
                try await Self.detached { try plan.apply() }
                online.phase = .local
                online.returning = false
                try record(online, for: task)
                guard try await restartOwnedTask(task, online: online, column: column, uuid: uuid) else {
                    throw CloudTask.Failure("The worker terminal is busy.")
                }
                showToast("“\(task.title)” is back here.")
            } catch {
                if task.cloudTask?.returning == true {
                    task.cloudTask?.returning = false
                    saveState()
                }
                showToast("Couldn’t bring the task back: \(error.localizedDescription) Try Resume Here again.", tone: .error)
            }
        }
    }

    // MARK: - Steps

    /// `archived`: the folder's archive size, for a task without a repository.
    private func confirmSendOnline(_ task: WorkspaceState, worker: CloudWorker, server: URL, origin: String?, archived: Int?) -> Bool {
        let place = CloudSettingsPane.name(server)
        let bytes = { (count: Int) in ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file) }
        let size = bytes((try? worker.transcript.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let code = origin.map { origin in
            "Its code: the commits not on origin yet and every change git doesn’t ignore, pushed to \(origin) as the hidden branch "
                + "\(CloudSnapshot.branch(title: task.title, taskID: worker.uuid)). Anyone who can read that repository can read the branch; "
                + "Nirux deletes it once the task is back."
        } ?? "Its folder, \(Self.homeAbbreviated(task.cwd, home: sideEffects.homeDirectory())): every file but those a .gitignore leaves out, "
            + "as an archive (\(bytes(archived ?? 0))), to \(place)."
        let alert = NSAlert()
        alert.messageText = "Send “\(task.title)” online?"
        alert.informativeText = [
            code,
            "Its Claude conversation (\(size)) and Claude’s memory notes for this project, to \(place).",
            "Claude stops here and goes on on the server. Resume Here brings the task back."
        ].joined(separator: "\n\n")
        alert.addButton(withTitle: "Send Online")
        alert.addButton(withTitle: "Cancel")
        return runModal(alert) == .alertFirstButtonReturn
    }

    /// What goes to the server, and what it was here (the snapshot isn't
    /// taken: `take` makes the commit).
    nonisolated private static func parcel(
        title: String, cwd: String, origin: String?, worker: CloudWorker, memory: URL
    ) throws -> (task: NiruxCloud.ImportTask, sent: [String: String]) {
        let notes = CloudTask.notes(in: memory)
        let folder = URL(fileURLWithPath: cwd)
        let session = NiruxCloud.Session(
            id: worker.sessionID, transcript: try String(contentsOf: worker.transcript, encoding: .utf8), memory: notes,
            archive: origin == nil ? try CloudSnapshot.encoded(CloudSnapshot.archive(folder)) : nil
        )
        let branch = CloudSnapshot.branch(title: title, taskID: worker.uuid)
        let workspace: NiruxCloud.Workspace = origin.map { .repository(url: $0, branch: branch) } ?? .folder
        return (NiruxCloud.ImportTask(title: title, workspace: workspace, session: session), notes.mapValues(CloudTask.digest))
    }

    private static let unconfirmedImport = CloudTask.Failure(
        "The server hasn’t confirmed this import. Claude stays stopped here. Try Resume Here when the server can confirm the conversation."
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
        guard await resumeLocally(task, column: column, uuid: uuid, sessionID: online.sessionID) else { return false }
        // Clear ownership and retain the deletion lease in the same durable write.
        if let cleanup = CloudBranchCleanup(task: online, cwd: task.cwd), !pendingCloudCleanups.contains(cleanup) {
            pendingCloudCleanups.append(cleanup)
        }
        try record(nil, for: task)
        retryCloudCleanups()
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

    /// Claude resumes `sessionID` in the worker's terminal; false when it
    /// couldn't start there.
    private func resumeLocally(_ task: WorkspaceState, column: ColumnState, uuid: String, sessionID: String) async -> Bool {
        guard let launch = Self.launch(of: .claude, resume: .session(sessionID), in: task) else { return false }
        let command = freshAgentCommand(launch, in: task, column: column, launchDirectory: task.cwd, worktreeBranch: task.gitBranch)
        let foreground = column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance
        guard let pty = column.pty, foreground == nil || foreground?.pid == pty.shellPID else { return false }
        return await restartWorker(
            CloudWorker(column: column, uuid: uuid, foreground: foreground, sessionID: sessionID, transcript: URL(fileURLWithPath: "/")),
            of: task, running: command, starting: true
        )
    }

    /// Restarts the worker's terminal with `command`, unless something was
    /// typed into it meanwhile; true once no agent runs in it any more, or,
    /// `starting`, once `command` starts: nothing else may still run there.
    private func restartWorker(_ worker: CloudWorker, of task: WorkspaceState, running command: String, starting: Bool = false) async -> Bool {
        guard !worker.column.isRestartingShell, !worker.column.isClosing else { return false }
        return await withCheckedContinuation { continuation in
            let answer = CloudAnswer(continuation)
            sideEffects.restartTaskTerminal(worker.column, command, {
                guard task.openColumns.contains(where: { $0 === worker.column }), worker.column.agentUUID == worker.uuid,
                      !task.isClosing, !worker.column.isClosing,
                      let pty = worker.column.pty, pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance == worker.foreground,
                      pty.taskResumeDraft(foreground: worker.foreground) == nil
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

    /// "~/Nirux Tasks/Review invoices".
    static func homeAbbreviated(_ path: String, home: String) -> String {
        path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    static func onlineNotice(_ server: URL) -> String {
        "printf '%s\\n' " + shellQuotedArgument("This task runs on Nirux Cloud (\(CloudSettingsPane.name(server))). Resume Here brings it back.")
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
