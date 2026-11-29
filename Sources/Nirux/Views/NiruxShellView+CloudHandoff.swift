import AppKit

// MARK: - Send Online / Resume Here

/// A Claude task moves to Nirux Cloud and back, one copy running at a time
/// (specs/Handoff.tla in nirux-cloud): its Claude stops here before the
/// server owns it, and starts here again only once the server handed its
/// conversation back. A move refused or failed half-way leaves the task
/// running here, its files and conversation as they were.
extension NiruxShellView {
    /// The worker a task moves with.
    struct CloudWorker {
        let column: ColumnState
        let uuid: String
        let foreground: ProcessInstance?
        let sessionID: String
        let transcript: URL
    }

    /// The server may have taken the task, or not: Claude stays stopped here.
    struct CloudUndecided: LocalizedError {
        let errorDescription: String?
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
        guard let online = task.cloudTask else { return cloudMoves.contains(task.id) ? "Going online…" : nil }
        return online.returning ? "Coming back…" : "Online on Nirux Cloud"
    }

    /// Why `task` can't go online now; else its worker, at its prompt:
    /// no turn running, no dialog open, nothing typed.
    func cloudWorker(_ task: WorkspaceState) -> Result<CloudWorker, CloudTask.Failure> {
        if task.cloudTask != nil { return .failure(.init("This task is already online.")) }
        let snapshot = ProcessSnapshot()
        guard let column = taskWorker(task, snapshot: snapshot), column.missionAgent(snapshot: snapshot) == .claude,
              let uuid = column.agentUUID, let pty = column.pty, !column.isRestartingShell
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
        guard !cloudMoves.contains(task.id) else { return showToast("This task is already on its way.") }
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
        cloudMoves.insert(task.id)
        let (cwd, title, isFolder) = (task.cwd, task.title, task.isFolderTask)
        let memory = ProjectMemory.locate(folder: cwd, home: sideEffects.homeDirectory(), environment: ProcessInfo.processInfo.environment).directory
        Task { [self] in
            defer {
                cloudMoves.remove(task.id)
                updateSidebar()
            }
            do {
                let known = Set(try await client.tasks().map(\.id))
                let origin = isFolder ? nil : try await Self.detached { try CloudSnapshot.originURL(in: cwd) }
                let archived = try await Self.detached { () throws -> Int? in
                    let parcel = try Self.parcel(title: title, cwd: cwd, origin: origin, worker: worker, memory: memory).task
                    try CloudTask.checkSize(parcel)
                    return parcel.session.archive.map { $0.utf8.count / 4 * 3 }
                }
                guard confirmSendOnline(task, worker: worker, server: client.server, origin: origin, archived: archived) else { return }
                guard case .success(let current) = cloudWorker(task), current.column === worker.column, current.foreground == worker.foreground
                else { return showToast("The task’s Claude moved on meanwhile. Nothing was sent.", tone: .error) }
                guard await restartWorker(worker, of: task, running: Self.onlineNotice(client.server)) else {
                    return showToast("Claude didn’t stop. Nothing was sent; the task runs here.", tone: .error)
                }
                sessionResume.forgetLaunch(in: worker.column)
                sessionLedger.closeSessions(ofWorker: worker.uuid, at: Date().timeIntervalSince1970)
                do {
                    task.cloudTask = try await handOver(title: title, cwd: cwd, origin: origin, worker: worker, memory: memory, to: client, known: known)
                    saveState()
                    showToast("“\(title)” runs on Nirux Cloud now. Resume Here brings it back.")
                } catch let undecided as CloudUndecided {
                    showToast(undecided.errorDescription ?? "", tone: .error)
                } catch {
                    let resumed = await resumeLocally(task, column: worker.column, uuid: worker.uuid, sessionID: worker.sessionID)
                    showToast("Couldn’t send the task online: \(error.localizedDescription) "
                        + (resumed ? "It runs here again, as it was." : Self.resumeByHand(worker.sessionID)), tone: .error)
                }
            } catch {
                showToast("Couldn’t send the task online: \(error.localizedDescription)", tone: .error)
            }
        }
    }

    /// Asks the server for the task back, waits while its Claude stops
    /// there, then puts its conversation and code back here and resumes it.
    func resumeHere(_ task: WorkspaceState) {
        guard let online = task.cloudTask else { return }
        guard !cloudMoves.contains(task.id) else { return showToast("This task is already coming back.") }
        let client: NiruxCloudClient
        do {
            guard let found = try cloudClient(for: online.server) else {
                return showToast("Nirux has no token for \(CloudSettingsPane.name(online.server)): connect it in Settings › Nirux Cloud.", tone: .error)
            }
            client = found
        } catch {
            return showToast("The Keychain didn’t give Nirux the server’s token: \(error.localizedDescription)", tone: .error)
        }
        guard let column = task.columns.first(where: { $0.agentUUID != nil && !$0.isClosing && !$0.isRestartingShell }),
              let uuid = column.agentUUID else { return showToast("The task has no terminal to resume Claude in.", tone: .error) }
        cloudMoves.insert(task.id)
        let cwd = task.cwd
        let home = sideEffects.homeDirectory()
        Task { [self] in
            defer {
                cloudMoves.remove(task.id)
                updateSidebar()
            }
            do {
                guard try await Self.detached({ try CloudSnapshot.isUnchanged(since: online.taken, in: cwd) }) else { throw CloudSnapshot.changedHere }
                try await client.request(online.id, side: .mac)
                task.cloudTask?.returning = true
                saveState()
                updateSidebar()
                let deadline = Date().addingTimeInterval(Self.cloudWait)
                while true {
                    guard let held = try await client.tasks().first(where: { $0.id == online.id }) else {
                        throw CloudTask.Failure("The server no longer has this task.")
                    }
                    if held.owner == .mac { break }
                    guard Date() < deadline else { throw CloudTask.Failure("Claude didn’t stop on the server within 10 minutes.") }
                    try await Task.sleep(for: .seconds(3))
                }
                guard let session = try await client.session(online.id, side: .mac) else {
                    throw CloudTask.Failure("The server holds no conversation for this task.")
                }
                try await Self.detached { try Self.putBack(session, online: online, cwd: cwd, home: home) }
                task.cloudTask = nil
                saveState()
                let resumed = await resumeLocally(task, column: column, uuid: uuid, sessionID: session.id)
                if let branch = online.branch {
                    _ = try? await Self.detached { try CloudSnapshot.deleteBranch(branch, in: cwd) }
                }
                showToast(resumed ? "“\(task.title)” is back here." : "“\(task.title)” is back. " + Self.resumeByHand(session.id),
                          tone: resumed ? .info : .error)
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
        title: String, cwd: String, origin: String?, worker: CloudWorker, memory: URL, taken: CloudSnapshot.Taken? = nil
    ) throws -> (task: NiruxCloud.ImportTask, sent: [String: String], taken: CloudSnapshot.Taken?) {
        let notes = CloudTask.notes(in: memory)
        let folder = URL(fileURLWithPath: cwd)
        let session = NiruxCloud.Session(
            id: worker.sessionID, transcript: try String(contentsOf: worker.transcript, encoding: .utf8), memory: notes,
            archive: origin == nil ? try CloudSnapshot.encoded(CloudSnapshot.archive(folder)) : nil
        )
        let branch = CloudSnapshot.branch(title: title, taskID: worker.uuid)
        let workspace: NiruxCloud.Workspace = origin.map { .repository(url: $0, branch: branch) } ?? .folder
        let folderTaken = origin == nil ? CloudSnapshot.Taken(commit: nil, head: nil, content: try CloudSnapshot.digest(of: folder)) : nil
        return (NiruxCloud.ImportTask(title: title, workspace: workspace, session: session), notes.mapValues(CloudTask.digest), taken ?? folderTaken)
    }

    /// Takes the code and the conversation to the server; the task it made.
    private func handOver(
        title: String, cwd: String, origin: String?, worker: CloudWorker, memory: URL, to client: NiruxCloudClient, known: Set<String>
    ) async throws -> CloudTask {
        let branch = CloudSnapshot.branch(title: title, taskID: worker.uuid)
        let (parcel, sent, taken) = try await Self.detached { () throws -> (NiruxCloud.ImportTask, [String: String], CloudSnapshot.Taken) in
            let taken = origin == nil ? nil : try CloudSnapshot.take(in: cwd)
            let parcel = try Self.parcel(title: title, cwd: cwd, origin: origin, worker: worker, memory: memory, taken: taken)
            try CloudTask.checkSize(parcel.task)
            if let commit = taken?.commit { try CloudSnapshot.push(commit, to: branch, in: cwd) }
            guard let made = parcel.taken else { throw CloudTask.Failure("Nirux couldn’t read the task’s code.") }
            return (parcel.task, parcel.sent, made)
        }
        let made = { (id: String) in
            CloudTask(id: id, server: client.server, sessionID: worker.sessionID, branch: origin == nil ? nil : branch, taken: taken, memorySent: sent)
        }
        let dropBranch = { () async in
            if origin != nil { _ = try? await Self.detached { try CloudSnapshot.deleteBranch(branch, in: cwd) } }
        }
        do {
            return made(try await client.importTask(parcel))
        } catch let refused as NiruxCloudClient.Failure where refused.saysTheTaskWasNotTaken {
            await dropBranch()
            throw refused
        } catch {
            // The server may have taken it, its answer lost: one it didn't
            // list before, by this title, is it.
            var listed = false
            for attempt in 0..<5 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(3)) }
                guard let tasks = try? await client.tasks() else { continue }
                if let found = tasks.first(where: { !known.contains($0.id) && $0.title == title }) { return made(found.id) }
                listed = true
            }
            guard listed else {
                throw CloudUndecided(errorDescription: "Nirux couldn’t tell whether \(CloudSettingsPane.name(client.server)) took the task, "
                    + "so Claude stays stopped here. Check Nirux Cloud; to go on here, run claude --resume \(worker.sessionID) in the task’s terminal.")
            }
            await dropBranch()
            throw error
        }
    }

    /// The conversation, then the code, back where they were.
    nonisolated private static func putBack(_ session: NiruxCloud.Session, online: CloudTask, cwd: String, home: String) throws {
        let environment = ProcessInfo.processInfo.environment
        let project = CloudTask.claudeProjectFolder(cwd: cwd, home: home, environment: environment)
        let memory = ProjectMemory.locate(folder: cwd, home: home, environment: environment).directory
        try CloudTask.restore(session, projectFolder: project, memory: memory, sent: online.memorySent)
        if let branch = online.branch {
            try CloudSnapshot.bringBack(branch, taken: online.taken, in: cwd)
        } else {
            guard let archive = session.archive.flatMap({ Data(base64Encoded: $0) }) else {
                throw CloudTask.Failure("The server sent no files for this folder task.")
            }
            try CloudSnapshot.unpack(archive, into: URL(fileURLWithPath: cwd), taken: online.taken)
        }
    }

    /// Claude resumes `sessionID` in the worker's terminal; false when it
    /// couldn't start there.
    private func resumeLocally(_ task: WorkspaceState, column: ColumnState, uuid: String, sessionID: String) async -> Bool {
        guard let launch = Self.launch(of: .claude, resume: .session(sessionID), in: task) else { return false }
        let command = freshAgentCommand(launch, in: task, column: column, launchDirectory: task.cwd, worktreeBranch: task.gitBranch)
        let foreground = column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance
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
                guard let pty = worker.column.pty, pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance == worker.foreground,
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

    static func resumeByHand(_ sessionID: String) -> String {
        "Claude didn’t start in its terminal: run claude --resume \(sessionID) there."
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
