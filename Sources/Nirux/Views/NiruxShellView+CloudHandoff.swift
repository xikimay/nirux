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

    /// The client of `server`, with the token Settings › Nirux Cloud saved
    /// for it; nil without one.
    func cloudClient(for server: URL) -> NiruxCloudClient? {
        (try? sideEffects.cloudTokens.token(for: server)).flatMap { $0 }.map {
            NiruxCloudClient(server: server, token: $0, transport: sideEffects.cloudTransport)
        }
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
        let place = CloudSettingsPane.name(online.server)
        return online.returning ? "Coming back from \(place)…" : "Online · runs on \(place)"
    }

    /// Why `task` can't go online now; else its worker.
    func cloudWorker(_ task: WorkspaceState) -> Result<CloudWorker, CloudTask.Failure> {
        if task.cloudTask != nil { return .failure(.init("This task is already online.")) }
        if cloudMoves.contains(task.id) { return .failure(.init("This task is already on its way.")) }
        let snapshot = ProcessSnapshot()
        guard let column = taskWorker(task, snapshot: snapshot), column.missionAgent(snapshot: snapshot) == .claude,
              let uuid = column.agentUUID, let pty = column.pty, !column.isRestartingShell
        else { return .failure(.init("Send Online takes a task whose worker is Claude Code.")) }
        guard let record = previousSession(of: task, agentUUID: uuid), record.agent == .claude,
              let transcript = record.transcriptPath, FileManager.default.fileExists(atPath: transcript)
        else { return .failure(.init("Nirux couldn’t find this task’s Claude conversation.")) }
        let foreground = pty.foregroundProcess(snapshot: snapshot)?.instance
        guard pty.cachedAgentState == .idle, pty.taskResumeDraft(foreground: foreground) == nil else {
            return .failure(.init("Claude is busy. Send the task online once it waits at its prompt, with nothing typed."))
        }
        return .success(CloudWorker(
            column: column, uuid: uuid, foreground: foreground, sessionID: record.sessionID, transcript: URL(fileURLWithPath: transcript)
        ))
    }

    /// Asks, naming what leaves the Mac and where, then stops the task's
    /// Claude and hands the task to the server.
    func sendOnline(_ task: WorkspaceState) {
        guard let server = Self.currentCloudServer(), let client = cloudClient(for: server) else {
            return showToast("Connect a server in Settings › Nirux Cloud first.", tone: .error)
        }
        let worker: CloudWorker
        switch cloudWorker(task) {
        case .failure(let refusal): return showToast(refusal.errorDescription ?? "", tone: .error)
        case .success(let found): worker = found
        }
        cloudMoves.insert(task.id)
        Task { [self] in
            defer {
                cloudMoves.remove(task.id)
                updateSidebar()
            }
            do {
                let before = Set(try await client.tasks().map(\.id))
                let origin = task.isFolderTask ? nil : try await Self.detached { try CloudSnapshot.originURL(in: task.cwd) }
                guard confirmSendOnline(task, worker: worker, server: server, origin: origin) else { return }
                guard case .success(let current) = cloudWorker(task), current.column === worker.column, current.foreground == worker.foreground
                else { return showToast("The task’s Claude moved on meanwhile. Nothing was sent.", tone: .error) }
                guard await restartWorker(worker, of: task, running: Self.onlineNotice(server)) else {
                    return showToast("Claude didn’t stop. Nothing was sent; the task runs here.", tone: .error)
                }
                sessionResume.forgetLaunch(in: worker.column)
                sessionLedger.closeSessions(ofWorker: worker.uuid, at: Date().timeIntervalSince1970)
                do {
                    task.cloudTask = try await handOver(task, worker: worker, to: client, origin: origin, known: before)
                    saveState()
                    showToast("“\(task.title)” runs on Nirux Cloud now. Resume Here brings it back.")
                } catch {
                    await resumeLocally(task, worker: worker)
                    showToast("Couldn’t send the task online: \(error.localizedDescription) It runs here again, as it was.", tone: .error)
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
        guard let client = cloudClient(for: online.server) else {
            return showToast("Nirux has no token for \(CloudSettingsPane.name(online.server)): connect it in Settings › Nirux Cloud.", tone: .error)
        }
        guard let column = task.columns.first(where: { $0.agentUUID != nil && !$0.isClosing && !$0.isRestartingShell }),
              let uuid = column.agentUUID else { return showToast("The task has no terminal to resume Claude in.", tone: .error) }
        cloudMoves.insert(task.id)
        Task { [self] in
            defer {
                cloudMoves.remove(task.id)
                updateSidebar()
            }
            do {
                let cwd = task.cwd
                guard try await Self.detached({ try CloudSnapshot.isUnchanged(since: online.taken, in: cwd) }) else { throw CloudSnapshot.changedHere }
                try await client.request(online.id, side: .mac)
                task.cloudTask?.returning = true
                saveState()
                updateSidebar()
                while try await client.tasks().first(where: { $0.id == online.id })?.owner != .mac {
                    try await Task.sleep(for: .seconds(3))
                    guard task.cloudTask == online.returned, workspaces.contains(where: { $0 === task }) else { return }
                }
                guard let session = try await client.session(online.id, side: .mac) else {
                    throw CloudTask.Failure("The server holds no conversation for this task.")
                }
                let home = sideEffects.homeDirectory()
                try await Self.detached {
                    try Self.putBack(session, online: online, cwd: cwd, home: home)
                }
                let worker = CloudWorker(column: column, uuid: uuid, foreground: nil, sessionID: online.sessionID, transcript: URL(fileURLWithPath: "/"))
                task.cloudTask = nil
                saveState()
                await resumeLocally(task, worker: worker)
                if let branch = online.branch {
                    _ = try? await Self.detached { try CloudSnapshot.deleteBranch(branch, in: cwd) }
                }
                showToast("“\(task.title)” is back here.")
            } catch {
                showToast("Couldn’t bring the task back: \(error.localizedDescription) It stays online; try Resume Here again.", tone: .error)
            }
        }
    }

    // MARK: - Steps

    private func confirmSendOnline(_ task: WorkspaceState, worker: CloudWorker, server: URL, origin: String?) -> Bool {
        let place = CloudSettingsPane.name(server)
        let size = { (url: URL) in
            ByteCountFormatter.string(fromByteCount: Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0), countStyle: .file)
        }
        let code = origin.map { origin in
            "Its code: the last commit and every change git doesn’t ignore, pushed to \(origin) as the hidden branch "
                + "\(CloudSnapshot.branch(title: task.title, taskID: task.id)). Anyone who can read that repository can read the branch; "
                + "Nirux deletes it once the task is back."
        } ?? "Its folder, \(task.cwd), as an archive, to \(place)."
        let alert = NSAlert()
        alert.messageText = "Send “\(task.title)” online?"
        alert.informativeText = [
            code,
            "Its Claude conversation (\(size(worker.transcript))) and Claude’s memory notes for this project, to \(place).",
            "Claude stops here and goes on on the server. Resume Here brings the task back."
        ].joined(separator: "\n\n")
        alert.addButton(withTitle: "Send Online")
        alert.addButton(withTitle: "Cancel")
        return runModal(alert) == .alertFirstButtonReturn
    }

    /// Takes the code and the conversation to the server; the task it made.
    private func handOver(
        _ task: WorkspaceState, worker: CloudWorker, to client: NiruxCloudClient, origin: String?, known: Set<String>
    ) async throws -> CloudTask {
        let (cwd, title, branch) = (task.cwd, task.title, CloudSnapshot.branch(title: task.title, taskID: task.id))
        let memory = ProjectMemory.locate(folder: cwd, home: sideEffects.homeDirectory(), environment: ProcessInfo.processInfo.environment).directory
        let (taken, session) = try await Self.detached { () throws -> (CloudSnapshot.Taken, NiruxCloud.Session) in
            if origin == nil {
                let folder = URL(fileURLWithPath: cwd)
                let taken = CloudSnapshot.Taken(commit: nil, head: nil, content: try CloudSnapshot.digest(of: folder))
                return (taken, try CloudTask.session(id: worker.sessionID, transcript: worker.transcript, memory: memory, archive: try CloudSnapshot.archive(folder)))
            }
            let session = try CloudTask.session(id: worker.sessionID, transcript: worker.transcript, memory: memory, archive: nil)
            let taken = try CloudSnapshot.take(in: cwd)
            try CloudSnapshot.push(taken.commit ?? "", to: branch, in: cwd)
            return (taken, session)
        }
        let workspace: NiruxCloud.Workspace = origin.map { .repository(url: $0, branch: branch) } ?? .folder
        do {
            let id = try await client.importTask(NiruxCloud.ImportTask(title: title, workspace: workspace, session: session))
            return CloudTask(id: id, server: client.server, sessionID: worker.sessionID, branch: origin == nil ? nil : branch, taken: taken)
        } catch let refused as NiruxCloudClient.Failure {
            if origin != nil { _ = try? await Self.detached { try CloudSnapshot.deleteBranch(branch, in: cwd) } }
            throw refused
        } catch {
            // The answer may be lost after the server took the task: one it
            // didn't list before, by this title, is it.
            if let made = try? await client.tasks().first(where: { !known.contains($0.id) && $0.title == title }) {
                return CloudTask(id: made.id, server: client.server, sessionID: worker.sessionID, branch: origin == nil ? nil : branch, taken: taken)
            }
            if origin != nil { _ = try? await Self.detached { try CloudSnapshot.deleteBranch(branch, in: cwd) } }
            throw error
        }
    }

    /// The conversation and the code back where they were.
    nonisolated private static func putBack(_ session: NiruxCloud.Session, online: CloudTask, cwd: String, home: String) throws {
        let environment = ProcessInfo.processInfo.environment
        let project = URL(fileURLWithPath: ProjectMemory.configDirectory(home: home, environment: environment))
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(ProjectMemory.encodedProjectName(cwd.realPath ?? cwd), isDirectory: true)
        let memory = ProjectMemory.locate(folder: cwd, home: home, environment: environment).directory
        if let branch = online.branch {
            try CloudSnapshot.bringBack(branch, taken: online.taken, in: cwd)
        } else {
            guard let archive = session.archive.flatMap({ Data(base64Encoded: $0) }) else {
                throw CloudTask.Failure("The server sent no files for this folder task.")
            }
            try CloudSnapshot.unpack(archive, into: URL(fileURLWithPath: cwd), taken: online.taken)
        }
        try CloudTask.restore(session, projectFolder: project, memory: memory)
    }

    /// Claude resumes its conversation in the worker's terminal.
    private func resumeLocally(_ task: WorkspaceState, worker: CloudWorker) async {
        guard let launch = Self.launch(of: .claude, resume: .session(worker.sessionID), in: task) else { return }
        let command = freshAgentCommand(launch, in: task, column: worker.column, launchDirectory: task.cwd, worktreeBranch: task.gitBranch)
        _ = await restartWorker(CloudWorker(
            column: worker.column, uuid: worker.uuid, foreground: worker.column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance,
            sessionID: worker.sessionID, transcript: worker.transcript
        ), of: task, running: command)
    }

    /// Restarts the worker's terminal with `command`, unless something was
    /// typed into it meanwhile; true once no agent runs in it any more.
    private func restartWorker(_ worker: CloudWorker, of task: WorkspaceState, running command: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = CloudAnswer(continuation)
            sideEffects.restartTaskTerminal(worker.column, command, {
                guard let pty = worker.column.pty, pty.foregroundProcess(snapshot: ProcessSnapshot())?.instance == worker.foreground,
                      pty.taskResumeDraft(foreground: worker.foreground) == nil
                else { return answer.give(false) }
                worker.column.setLaunch(directory: task.cwd, environment: task.terminalEnvironment(agentUUID: worker.uuid))
                return true
            }) { stillRunning in
                answer.give(!stillRunning.contains { CodingAgent(launchable: $0) != nil })
            }
            // Refused before asking (already restarting, no terminal).
            if !worker.column.isRestartingShell { answer.give(false) }
        }
    }

    static func onlineNotice(_ server: URL) -> String {
        "printf '%s\\n' " + shellQuotedArgument("This task runs on Nirux Cloud (\(CloudSettingsPane.name(server))). Resume Here brings it back.")
    }

    nonisolated static func detached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(operation: work).value
    }
}

extension CloudTask {
    /// The same task, as Resume Here marks it.
    var returned: CloudTask {
        var task = self
        task.returning = true
        return task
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
