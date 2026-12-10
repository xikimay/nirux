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

    func captureFinishedTask(_ task: WorkspaceState, snapshot: ProcessSnapshot, branch: String?, head: String?) -> ClosedFinishedTask? {
        guard let folder = FileStamp(following: task.cwd) else { return nil }
        var saved = persistedWorkspace(task, snapshot: snapshot)
        let front = task.front.map { column in
            saved.columns.append(persistedColumn(column, in: task, snapshot: snapshot))
            saved.focusedColumnIndex = task.focusedIndex
            return ClosedFinishedTask.FrontEditor(shown: task.isFrontShown, rowWidth: column.rowWidthFraction,
                returnIndex: task.frontReturnIndex, pill: task.frontPill)
        }
        let processes = task.columns.compactMap(\.pty?.shellPID).flatMap { snapshot.tree(of: $0) }
        let checkout = ClosedFinishedTask.Checkout(path: task.cwd, folder: folder, branch: branch, head: head)
        return ClosedFinishedTask(saved: saved, checkout: checkout, front: front, processes: processes)
    }

    func offerFinishedCloseUndo(_ tasks: [ClosedFinishedTask], order: [String]) {
        dismissFinishedCloseUndo()
        let panel = ActionBanner()
        let deadline = sideEffects.wallNow().addingTimeInterval(60)
        let count = tasks.count
        let message = count == 1 ? "1 task closed" : "\(count) tasks closed"
        finishedCloseUndo = FinishedCloseUndo(tasks: tasks, order: order,
            deadline: deadline, banner: panel)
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
        restoreFinishedTasks(offer.tasks[...], order: offer.order, resumed: [], notices: [])
    }

    func canReopenFinishedConversation(_ agent: CodingAgent, session: String) -> Bool {
        guard let record = sessionLedger.session(agent: agent, sessionID: session) else { return true }
        return AgentSessionResume.hasTranscript(for: record)
    }

    private func restoreFinishedTasks(_ tasks: ArraySlice<ClosedFinishedTask>, order: [String], resumed: Set<String>, notices: [String]) {
        guard let record = tasks.first else {
            if !notices.isEmpty { presentToast(notices.joined(separator: "\n"), tone: .info, wraps: true) }
            return
        }
        sideEffects.checkFinishedUndo(record) { [weak self] refusal, processesEnded in
            guard let self else { return }
            var notices = notices
            var resumed = resumed
            if let reason = record.checkout.sameFolder ? refusal : "its folder is gone or was replaced" {
                notices.append("“\(NiruxURLRequest.displaySafe(record.saved.title))” stayed closed because \(reason).")
            } else if let notice = self.restoreFinishedTask(record, order: order, processesEnded: processesEnded, resumed: &resumed),
                      !notices.contains(notice) {
                notices.append(notice)
            }
            self.restoreFinishedTasks(tasks.dropFirst(), order: order, resumed: resumed, notices: notices)
        }
    }

    private func restoreFinishedTask(
        _ record: ClosedFinishedTask, order: [String], processesEnded: Bool, resumed: inout Set<String>
    ) -> String? {
        var saved = record.saved
        guard let id = saved.id, !workspaces.contains(where: { $0.id == id && !$0.isClosing }) else { return nil }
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
            guard let (agent, session) = saved.columns[index].finishedAgentSession else { continue }
            if !processesEnded || HeldAgentSession.find(session, in: holders) != nil || !canReopenFinishedConversation(agent, session: session)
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
            if !resumeDeferredAgent(column, in: task, explainResumeFailure: true), column.takeDeferredAgent() != nil {
                column.restoredColumn = nil
                column.startShell()
                usedFreshTerminal = true
            }
        }
        relayout(animated: false)
        updateSidebar()
        saveState()
        return usedFreshTerminal ? "A saved conversation was unavailable. Its column opened a fresh terminal." : nil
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
