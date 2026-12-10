import AppKit

extension NiruxShellView {
    struct ClosedFinishedTask {
        let saved: PersistedWorkspace
        let folder: FileStamp
        struct FrontEditor {
            let shown: Bool
            let rowWidth: CGFloat?
            let returnIndex: Int
            let pill: String?
        }
        let front: FrontEditor?
        let processes: [(process: ProcessInstance, name: String)]

        var folderStillExists: Bool {
            guard let current = FileStamp(following: saved.cwd) else { return false }
            return current.inode == folder.inode && current.device == folder.device
        }
    }

    struct FinishedCloseUndo {
        let tasks: [ClosedFinishedTask]
        let order: [String]
        let deadline: TimeInterval
        let banner: ActionBanner
    }

    func captureFinishedTask(_ task: WorkspaceState, snapshot: ProcessSnapshot) -> ClosedFinishedTask? {
        guard let folder = FileStamp(following: task.cwd) else { return nil }
        var saved = persistedWorkspace(task, snapshot: snapshot)
        let front = task.front.map { column in
            saved.columns.append(persistedColumn(column, in: task, snapshot: snapshot))
            saved.focusedColumnIndex = task.focusedIndex
            return ClosedFinishedTask.FrontEditor(shown: task.isFrontShown, rowWidth: column.rowWidthFraction,
                returnIndex: task.frontReturnIndex, pill: task.frontPill)
        }
        let processes = task.columns.compactMap(\.pty?.shellPID).flatMap { snapshot.tree(of: $0) }
        return ClosedFinishedTask(saved: saved, folder: folder, front: front, processes: processes)
    }

    func offerFinishedCloseUndo(_ tasks: [ClosedFinishedTask], order: [String]) {
        dismissFinishedCloseUndo()
        let panel = ActionBanner()
        let duration: TimeInterval = 60
        let count = tasks.count
        let message = count == 1 ? "1 task closed" : "\(count) tasks closed"
        finishedCloseUndo = FinishedCloseUndo(tasks: tasks, order: order,
            deadline: ProcessInfo.processInfo.systemUptime + duration, banner: panel)
        panel.show(message, actions: [.init(title: Self.undoTitle) { [weak self, weak panel] _ in
            guard let self, let panel, self.finishedCloseUndo?.banner === panel else { return }
            self.undoFinishedClose()
        }])
        panel.onClose = { [weak self, weak panel] in
            guard let self, let panel, self.finishedCloseUndo?.banner === panel else { return }
            self.dismissFinishedCloseUndo()
        }
        addSubview(panel, positioned: .above, relativeTo: nil)
        layoutToast()
        NSAccessibility.post(element: window ?? panel, notification: .announcementRequested,
            userInfo: [.announcement: message + ". Undo available for one minute.", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        sideEffects.afterCommit(duration) { [weak self, weak panel] in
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

    func validateFinishedCloseUndo() {
        guard let offer = finishedCloseUndo else { return }
        if ProcessInfo.processInfo.systemUptime >= offer.deadline || !offer.tasks.allSatisfy(\.folderStillExists) {
            dismissFinishedCloseUndo()
        }
    }

    private func undoFinishedClose() {
        validateFinishedCloseUndo()
        guard let offer = finishedCloseUndo else { return }
        dismissFinishedCloseUndo()
        Self.waitForExit(offer.tasks.flatMap(\.processes)) { [weak self] stillRunning in
            guard let self else { return }
            guard offer.tasks.allSatisfy(\.folderStillExists) else {
                return self.showToast("Undo expired because a task folder is gone.")
            }
            self.restoreFinishedTasks(offer, processesEnded: stillRunning.isEmpty)
        }
    }

    func canReopenFinishedConversation(_ agent: CodingAgent, session: String) -> Bool {
        guard let record = sessionLedger.session(agent: agent, sessionID: session) else { return true }
        return AgentSessionResume.hasTranscript(for: record)
    }

    private func restoreFinishedTasks(_ offer: FinishedCloseUndo, processesEnded: Bool) {
        var open = workspaces
        let savedIDs = Set(offer.tasks.compactMap(\.saved.id))
        open.removeAll { task in
            guard task.isClosing, savedIDs.contains(task.id) else { return false }
            task.containerView.removeFromSuperview()
            return true
        }
        var claims = RestoreClaims()
        claims.boardSpaces = Set(open.filter { $0.columns.contains { $0.projectBoard != nil } }.map(\.profileID))
        claims.reviewWorktrees = open.flatMap { $0.columns.compactMap { $0.branchReview?.worktree } }
        let holders = agentSessionHolders(snapshot: ProcessSnapshot())
        var resumed = Set<String>()
        var restored: [WorkspaceState] = []
        var usedFreshTerminal = false
        for record in offer.tasks {
            var saved = record.saved
            guard let id = saved.id, !open.contains(where: { $0.id == id }) else { continue }
            let stillRunning = !processesEnded && record.processes.contains { ProcessInstance.running(pid: $0.process.pid) == $0.process }
            for index in saved.columns.indices {
                guard let (agent, session) = saved.columns[index].finishedAgentSession else { continue }
                if stillRunning || HeldAgentSession.find(session, in: holders) != nil || !canReopenFinishedConversation(agent, session: session)
                    || !resumed.insert(session.lowercased()).inserted {
                    saved.columns[index].columnType = .terminal
                    usedFreshTerminal = true
                }
            }
            let task = restoreWorkspace(saved, folder: (saved.cwd, false), profileID: workspaceStore.targetProfileID(for: saved.profileID),
                isLead: false, missionChildParents: [:], missionHandoffs: Self.currentMissionHandoffsEnabled(), claims: &claims)
            if let front = record.front, task.bringToFront(task.columns.count - 1) {
                task.front?.rowWidthFraction = front.rowWidth
                task.frontReturnIndex = front.returnIndex
                task.frontPill = front.pill
                task.setFrontShown(front.shown, duration: nil)
                task.focusedIndex = saved.focusedColumnIndex
            }
            let following = Set(offer.order.drop { $0 != id }.dropFirst())
            open.insert(task, at: open.firstIndex { following.contains($0.id) } ?? open.endIndex)
            verticalStrip.addSubview(task.containerView)
            restored.append(task)
        }
        workspaceStore.replaceWorkspaces(open)
        for task in restored {
            for column in task.columns where column.deferredAgent != nil {
                if !resumeDeferredAgent(column, in: task, explainResumeFailure: true), column.takeDeferredAgent() != nil {
                    column.restoredColumn = nil
                    column.startShell()
                    usedFreshTerminal = true
                }
            }
        }
        relayout(animated: false)
        updateSidebar()
        saveState()
        if usedFreshTerminal { showToast("A saved conversation was unavailable. Its column opened a fresh terminal.") }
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
