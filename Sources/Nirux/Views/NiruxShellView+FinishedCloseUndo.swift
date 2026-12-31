import AppKit

extension NiruxShellView {
    struct ClosedFinishedTask {
        struct Checkout: Sendable {
            let path: String
            let folder: FileStamp
            let branch: String?
            let head: String?

            var sameFolder: Bool {
                guard let current = FileStamp(following: path) else { return false }
                return current.inode == folder.inode && current.device == folder.device
            }

            func refusal() -> String? {
                guard sameFolder else { return "its folder is gone or was replaced" }
                switch GitDetect.observe(at: path, startFolder: path, timeout: 5) {
                case .notRepository:
                    return branch == nil && head == nil ? nil : "its folder is no longer a Git checkout"
                case .failure:
                    return "its checkout could not be verified"
                case .observed(let checkout):
                    if let current = checkout.branchName {
                        return current == branch ? nil : "its folder is now on " + NiruxURLRequest.displaySafe(current)
                    }
                    return branch == nil && head != nil && checkout.identity.head == head ? nil : "its folder is now on a detached HEAD"
                }
            }
        }

        struct FrontEditor {
            let shown: Bool
            let rowWidth: CGFloat?
            let returnIndex: Int
            let pill: String?
        }
        let saved: PersistedWorkspace
        let files: [String: AgentConversationFile]
        let checkout: Checkout
        let front: FrontEditor?
        let processes: [(process: ProcessInstance, name: String)]
    }

    struct FinishedCloseUndo {
        let tasks: [ClosedFinishedTask]
        let order: [String]
        let deadline: Date
        let banner: ActionBanner
    }

    func captureFinishedTask(
        _ task: WorkspaceState, snapshot: ProcessSnapshot, branch: String?, head: String?, files: [String: AgentConversationFile]
    ) -> ClosedFinishedTask? {
        guard let folder = FileStamp(following: task.cwd) else { return nil }
        var saved = persistedWorkspace(task, snapshot: snapshot)
        // Closing retires it: a restored task starts another.
        saved.cloudJournal = nil
        let front = task.front.map { column in
            saved.columns.append(persistedColumn(column, in: task, snapshot: snapshot))
            saved.focusedColumnIndex = task.focusedIndex
            return ClosedFinishedTask.FrontEditor(shown: task.isFrontShown, rowWidth: column.rowWidthFraction,
                returnIndex: task.frontReturnIndex, pill: task.frontPill)
        }
        let processes = task.columns.compactMap(\.pty?.shellPID).flatMap { snapshot.tree(of: $0) }
        let checkout = ClosedFinishedTask.Checkout(path: task.cwd, folder: folder, branch: branch, head: head)
        return ClosedFinishedTask(saved: saved, files: files, checkout: checkout, front: front, processes: processes)
    }

    func offerFinishedCloseUndo(_ tasks: [ClosedFinishedTask], order: [String], unsent: [UnsentText]) {
        dismissFinishedCloseUndo()
        let panel = ActionBanner()
        let deadline = sideEffects.wallNow().addingTimeInterval(60)
        let count = tasks.count
        let message = count == 1 ? "1 task closed" : "\(count) tasks closed"
        finishedCloseUndo = FinishedCloseUndo(tasks: tasks, order: order,
            deadline: deadline, banner: panel)
        let undo = ActionBanner.Action(title: Self.undoTitle) { [weak self, weak panel] _ in
            guard let self, let panel, self.finishedCloseUndo?.banner === panel else { return }
            self.undoFinishedClose()
        }
        panel.show(message, actions: [undo, copyAction(unsent)].compactMap(\.self))
        panel.onClose = { [weak self, weak panel] in
            guard let self, let panel, self.finishedCloseUndo?.banner === panel else { return }
            self.dismissFinishedCloseUndo()
        }
        addSubview(panel, positioned: .above, relativeTo: nil)
        layoutToast()
        NSAccessibility.post(element: window ?? panel, notification: .announcementRequested,
            userInfo: [.announcement: message + ". Undo available for one minute.", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        sideEffects.atWallTime(deadline) { [weak self, weak panel] in
            guard let self, let panel, self.finishedCloseUndo?.banner === panel else { return }
            self.dismissFinishedCloseUndo()
        }
        saveState()
    }

    func dismissFinishedCloseUndo() {
        guard let offer = finishedCloseUndo else { return }
        finishedCloseUndo = nil
        offer.banner.removeFromSuperview()
        layoutToast()
    }

    private func undoFinishedClose() {
        guard let offer = finishedCloseUndo else { return }
        dismissFinishedCloseUndo()
        guard sideEffects.wallNow() < offer.deadline else { return }
        restoreFinishedTasks(offer.tasks[...], order: offer.order, resumed: [], notices: [], restoredAny: false)
    }

    func finishedConversationFiles(of task: WorkspaceState, snapshot: ProcessSnapshot) -> [String: AgentConversationFile] {
        var files: [String: AgentConversationFile] = [:]
        for column in task.openColumns where column.deferredAgent != nil || column.liveAgent(snapshot: snapshot) != nil {
            guard let (agent, session) = persistedColumn(column, in: task, snapshot: snapshot).finishedAgentSession,
                  agent == .claude || agent == .codex else { continue }
            let foreground = column.pty?.foregroundProcess(snapshot: snapshot)
            let environment = foreground?.interactiveAgent == agent ? foreground.map { ProcessSnapshot.environment(of: $0.instance.pid) } : nil
            let env = environment ?? ProcessInfo.processInfo.environment.merging(column.launchEnvironment ?? [:]) { _, launch in launch }
            files[session.lowercased()] = AgentConversationFile(agent: agent, session: session,
                recordedPath: sessionLedger.session(agent: agent, sessionID: session)?.transcriptPath,
                home: env["HOME"] ?? sideEffects.homeDirectory(), environment: env)
        }
        return files
    }

    private func restoreFinishedTasks(
        _ tasks: ArraySlice<ClosedFinishedTask>, order: [String], resumed: Set<String>, notices: [String], restoredAny: Bool
    ) {
        guard let record = tasks.first else {
            if restoredAny {
                relayout(animated: false)
                updateSidebar()
                saveState()
            }
            if !notices.isEmpty { presentToast(notices.joined(separator: "\n"), tone: .info, wraps: true) }
            return
        }
        sideEffects.checkFinishedUndo(record) { [weak self] refusal, processesEnded, missing in
            guard let self else { return }
            var notices = notices
            var resumed = resumed
            var restored = restoredAny
            if let reason = record.checkout.sameFolder ? refusal : "its folder is gone or was replaced" {
                notices.append("“\(NiruxURLRequest.displaySafe(record.saved.title))” stayed closed because \(reason).")
            } else if let id = record.saved.id, !self.workspaces.contains(where: { $0.id == id && !$0.isClosing }) {
                let fresh = self.restoreFinishedTask(record, id: id, order: order, processesEnded: processesEnded, missing: missing, resumed: &resumed)
                let notice = "A saved conversation was unavailable. Its column opened a fresh terminal."
                if fresh && !notices.contains(notice) { notices.append(notice) }
                restored = true
            }
            self.restoreFinishedTasks(tasks.dropFirst(), order: order, resumed: resumed, notices: notices, restoredAny: restored)
        }
    }

    private func restoreFinishedTask(
        _ record: ClosedFinishedTask, id: String, order: [String], processesEnded: Bool, missing: Set<String>, resumed: inout Set<String>
    ) -> Bool {
        var saved = record.saved
        var open = workspaces
        if let closing = open.firstIndex(where: { $0.id == id }) {
            open.remove(at: closing).containerView.removeFromSuperview()
        }
        var claims = RestoreClaims()
        claims.boardSpaces = Set(open.filter { $0.columns.contains { $0.projectBoard != nil } }.map(\.profileID))
        claims.reviewWorktrees = open.flatMap { $0.columns.compactMap { $0.branchReview?.worktree } }
        let holders = agentSessionHolders(snapshot: ProcessSnapshot())
        var usedFreshTerminal = false
        for index in saved.columns.indices {
            guard let (_, session) = saved.columns[index].finishedAgentSession else { continue }
            if !processesEnded || HeldAgentSession.find(session, in: holders) != nil || missing.contains(session.lowercased())
                || !resumed.insert(session.lowercased()).inserted {
                saved.columns[index].columnType = .terminal
                usedFreshTerminal = true
            }
        }
        let task = restoreWorkspace(saved, folder: (saved.cwd, saved.mustVerifyMissionFolder), profileID: workspaceStore.targetProfileID(for: saved.profileID),
            isLead: false, missionChildParents: [:], missionHandoffs: Self.currentMissionHandoffsEnabled(), claims: &claims)
        if let front = record.front, task.bringToFront(task.columns.count - 1) {
            task.front?.rowWidthFraction = front.rowWidth
            task.frontReturnIndex = front.returnIndex
            task.frontPill = front.pill
            task.setFrontShown(front.shown, duration: nil)
            task.focusedIndex = saved.focusedColumnIndex
        }
        let predecessors = order.prefix { $0 != id }
        let successors = Set(order.dropFirst(predecessors.count + 1))
        let position = open.firstIndex { successors.contains($0.id) }
            ?? predecessors.reversed().lazy.compactMap { prior in open.firstIndex { $0.id == prior } }.first.map { $0 + 1 }
            ?? 0
        open.insert(task, at: position)
        verticalStrip.addSubview(task.containerView)
        workspaceStore.replaceWorkspaces(open)
        if keepsThread(task) {
            recordThread([.init(time: Date().timeIntervalSince1970, kind: .reopened)], of: task)
        }
        for column in task.columns where column.deferredAgent != nil {
            if !resumeDeferredAgent(column, in: task), column.takeDeferredAgent() != nil {
                column.restoredColumn = nil
                column.startShell()
                usedFreshTerminal = true
            }
        }
        return usedFreshTerminal
    }

}

extension PersistedColumn {
    var finishedAgentSession: (CodingAgent, String)? {
        switch resolvedType {
        case .claudeCode: claudeSessionID.map { (.claude, $0) }
        case .codex: codexSessionID.map { (.codex, $0) }
        case .grok: grokSessionID.map { (.grok, $0) }
        case .agy: agySessionID.map { (.agy, $0) }
        default: nil
        }
    }
}
