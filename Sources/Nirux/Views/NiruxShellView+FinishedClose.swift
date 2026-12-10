import AppKit

extension NiruxShellView {
    private struct FinishedRepository: Equatable, Sendable {
        let cwd: String
        let isFolderTask: Bool
        let folderWasNotSaved: Bool
        let finish: DailyPass.Finish

        var pullRequestNumber: Int? {
            switch finish {
            case .closedUnmerged(let number), .merged(let number): number
            case .resultSent: nil
            }
        }
    }

    private struct FinishedWork: Equatable, Sendable {
        var branch: String?
        var head: String?
        var commits = 0
        var changes: [WorktreeCleanup.StatusEntry] = []
        var verifiedFinish: DailyPass.Finish?
        var githubUnavailable = false
        var verified = false
        var mergedAtHead = false
        var refusal: String?

        init(_ repo: FinishedRepository, ghPath: String?) {
            guard !repo.folderWasNotSaved else { return }
            let cwd = repo.cwd
            switch GitDetect.observe(at: cwd, startFolder: cwd, timeout: 5) {
            case .notRepository where repo.isFolderTask:
                if case .resultSent = repo.finish { verified = true }
                else { refusal = "This folder has no pull request." }
            case .notRepository, .failure:
                refusal = "The task folder could not be inspected."
            case .observed(let context):
                let pr: PRInfo?
                if context.upstreamRepositoryObservation == .absent {
                    pr = nil
                } else if let gh = ghPath,
                          case .success(_, let found) = PRDetect.fetch(
                            branch: context.branch, ghPath: gh, context: context, timeout: 5, finishedNumber: repo.pullRequestNumber, includeDirtyHead: true
                          ) {
                    pr = found
                } else {
                    githubUnavailable = true
                    refusal = "Couldn’t check GitHub. Try again."
                    return
                }
                guard case .observed(let current) = GitDetect.observe(at: cwd, startFolder: cwd, timeout: 5),
                      current.branch == context.branch, current.upstreamRepositoryObservation == context.upstreamRepositoryObservation,
                      current.identity.resolvedRepositoryRoot == context.identity.resolvedRepositoryRoot,
                      let files = GitDetect.changedFilesAtHead(in: current, startFolder: cwd) else {
                    refusal = "Git could not verify the current checkout and its changes."
                    return
                }
                branch = current.branchName
                head = current.identity.head
                changes = files
                switch (repo.finish, pr?.state) {
                case (.merged(let number), .merged?) where pr?.number == number:
                    mergedAtHead = head != nil && pr?.headRefOid == head
                case (.closedUnmerged(let number), .closed?) where pr?.number == number: break
                case (.resultSent, .merged?) where pr?.headRefOid == head:
                    if let pr { verifiedFinish = .merged(pullRequest: pr.number) }
                    mergedAtHead = true
                case (.resultSent, .closed?) where pr?.headRefOid == head:
                    if let pr { verifiedFinish = .closedUnmerged(pullRequest: pr.number) }
                case (.resultSent, nil): break
                default:
                    refusal = pr?.state == .open ? "This checkout has an open pull request." : "Finish could not be verified for this checkout."
                    return
                }
                verified = true
                guard let head else { return }
                guard let count = GitDetect.localCommitCount(at: cwd, head: head, pushedHead: pr?.headRefOid) else {
                    refusal = "Git could not check for commits not pushed."
                    return
                }
                commits = count
            }
        }
    }

    private struct FinishedCandidate: Equatable {
        let entry: FinishedClosePreview.Entry
        let work: FinishedWork
        let files: [String: AgentConversationFile]
    }

    static let closeFinishedTasksTitle = "Close Finished Tasks…"

    func closeFinishedTasks() {
        guard !inspectingFinishedTasks else { return }
        let finished = sidebar.finishedTaskIDsForClose
        guard !finished.isEmpty else {
            showToast("No finished tasks in this space.")
            return
        }
        inspectingFinishedTasks = true
        inspectFinishedTasks(finished) { [weak self] candidates, _ in
            guard let self else { return }
            let checked = self.confirmFinishedTasks(candidates.map(\.entry))
            guard !checked.isEmpty else {
                self.inspectingFinishedTasks = false
                return
            }
            self.dismissFinishedCloseUndo()
            let selected = candidates.filter { checked.contains($0.entry.id) }
            self.closeCheckedTasks(selected[...], order: self.workspaces.map(\.id), closed: [], notices: [])
        }
    }

    private func closeCheckedTasks(
        _ pending: ArraySlice<FinishedCandidate>, order: [String], closed: [ClosedFinishedTask], notices: Set<String>
    ) {
        guard let next = pending.first else {
            inspectingFinishedTasks = false
            if !closed.isEmpty { offerFinishedCloseUndo(closed, order: order) }
            if !notices.isEmpty { showToast(notices.sorted().joined(separator: " ")) }
            return
        }
        inspectFinishedTasks([next.entry.id]) { [weak self] checked, snapshot in
            guard let self else { return }
            let changed = "Tasks that changed during the preview stayed open."
            if checked.first?.work.githubUnavailable == true {
                return self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed, notices: notices.union(["Couldn’t check GitHub. Try again."]))
            }
            guard next.entry.refusal == nil, checked.first == next,
                  let index = self.workspaces.firstIndex(where: { $0.id == next.entry.id }) else {
                return self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed, notices: notices.union([changed]))
            }
            let task = self.workspaces[index]
            guard let saved = self.captureFinishedTask(task, snapshot: snapshot, branch: next.work.branch, head: next.work.head, files: next.files) else {
                return self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed, notices: notices.union([changed]))
            }
            guard self.endFollowedMissions(of: task) else {
                return self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed, notices: notices.union(["Couldn’t save Mission completion. The affected tasks stayed open."]))
            }
            self.closeWorkspace(at: index, refocusing: false)
            guard task.isClosing else {
                return self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed, notices: notices.union([changed]))
            }
            task.columns.forEach { $0.pty?.hangUp() }
            self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed + [saved], notices: notices)
        }
    }

    private func inspectFinishedTasks(_ ids: Set<String>, done: @escaping @MainActor ([FinishedCandidate], ProcessSnapshot) -> Void) {
        let space = activeProfileID
        let snapshot = ProcessSnapshot()
        let targets = workspaces.filter { ids.contains($0.id) && $0.profileID == space }.compactMap { task -> (String, FinishedRepository, [String: AgentConversationFile])? in
            guard let finish = sidebar.lastInfos.first(where: { $0.id == task.id })?.finish else { return nil }
            return (task.id, FinishedRepository(
                cwd: task.cwd, isFolderTask: task.isFolderTask, folderWasNotSaved: task.mustVerifyMissionFolder, finish: finish
            ), finishedConversationFiles(of: task, snapshot: snapshot))
        }
        let ghPath = worktreeCleanupTools().ghPath
        Self.offMain({
            targets.map { id, repo, files in
                (id: id, repo: repo, work: FinishedWork(repo, ghPath: ghPath), files: files, missing: Set(files.filter { $0.value.isMissing }.keys))
            }
        }) { [weak self] reads in
            let snapshot = ProcessSnapshot()
            guard let self, self.activeProfileID == space else { return done([], snapshot) }
            self.updateSidebar(snapshot: snapshot)
            let finished = self.sidebar.finishedTaskIDsForClose
            let entries: [FinishedCandidate] = reads.compactMap { read in
                guard finished.contains(read.id),
                      let task = self.workspaces.first(where: { $0.id == read.id && $0.cwd == read.repo.cwd && !$0.isClosing }),
                      var info = self.sidebar.lastInfos.first(where: { $0.id == read.id && $0.finish == read.repo.finish })
                else { return nil }
                if let fresh = read.work.verifiedFinish { info.finish = fresh }
                info.unpushedCommits = read.work.commits
                info.hasUncommittedChanges = !read.work.changes.isEmpty
                let refusal = self.finishedCloseRefusal(task, snapshot: snapshot, merged: read.work.mergedAtHead, files: read.files, missing: read.missing) ?? read.work.refusal
                guard let entry = FinishedClosePreview.Entry(
                    info, agents: task.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) }, refusal: refusal, verified: read.work.verified
                ) else { return nil }
                return FinishedCandidate(entry: entry, work: read.work, files: read.files)
            }
            done(entries, snapshot)
        }
    }

    private func finishedCloseRefusal(
        _ task: WorkspaceState, snapshot: ProcessSnapshot, merged: Bool, files: [String: AgentConversationFile], missing: Set<String>
    ) -> String? {
        if task.mustVerifyMissionFolder { return "Saved before Nirux kept task folders · close it from its own menu" }
        if task === activeWorkspace { return "This task is on screen." }
        if let refusal = Self.taskTypeCloseRefusal(task) { return refusal }
        if task.openColumns.contains(where: { column in
            column.liveAgent(snapshot: snapshot) != nil && column.pty?.hasPromptDraft == true
        }) { return "An agent may have unsent input or a menu open." }
        if let refusal = leadCloseRefusal(of: task, snapshot: snapshot, branch: merged ? .merged : .unasked) { return refusal }
        if task.isResident { return Self.residentCloseRefusal(task.title) }
        if task.cloudJournal != nil { return "Closing would retire its cloud journal." }
        if workspaces.contains(where: { $0.mergeWaits.contains { $0.awaited.workspaceID == task.id } }) {
            return "Another task is waiting for this task’s merge."
        }
        if task.columns.contains(where: \.isClosing) { return "A column is still closing." }
        for column in task.openColumns {
            if column.pty?.agentMidTurnExit != nil { return "An interrupted agent still has a session to recover." }
            if column.webViewColumn?.isIsolated == true {
                return "Closing would erase its private browser session."
            }
            if column.webViewColumn != nil { return "Closing may discard unsaved browser form input." }
            let agent = column.liveAgent(snapshot: snapshot)
            if let pty = column.pty, !pty.hasExited {
                let foreground = pty.foregroundProcess(snapshot: snapshot)
                let agentPID = agent != nil && foreground?.interactiveAgent == agent?.agent ? foreground?.instance.pid : nil
                if let pid = pty.shellPID,
                   let job = snapshot.firstDescendantName(of: pid, excludingSubtree: agentPID, where: { _ in true }) {
                    return "A terminal has a job (\(job))."
                }
                if agent == nil, pty.shellHasDraft {
                    if let key = pty.shellInterruptKeyName {
                        return "A terminal may hold a draft command. Save it, then press \(key) at the empty shell prompt."
                    }
                    return "A terminal may hold a draft command. Save it before replacing this terminal."
                }
            }
            guard let kind = agent?.agent ?? column.deferredAgent?.launch.agent else { continue }
            let saved = persistedColumn(column, in: task, snapshot: snapshot)
            guard let (savedKind, session) = saved.finishedAgentSession, savedKind == kind, UUID(uuidString: session) != nil else {
                return "Nirux has no session ID to reopen this \(kind.name) conversation."
            }
            if (kind == .claude || kind == .codex) && files[session.lowercased()]?.agent != kind {
                return "The conversation changed while Nirux checked its file. Try again."
            }
            if missing.contains(session.lowercased()) {
                return "The conversation file is missing. Closing would lose this \(kind.name) session."
            }
        }
        return nil
    }

    private func confirmFinishedTasks(_ entries: [FinishedClosePreview.Entry]) -> [String] {
        guard !entries.isEmpty else { return [] }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Close finished tasks?"
        alert.informativeText = "Their folders and branches stay. Only tasks with no work left start checked."
        func update(_ button: NSButton, count: Int) {
            button.title = count == 1 ? "Close 1 Task" : "Close \(count) Tasks"
            button.isEnabled = count > 0
        }
        let preview = FinishedClosePreview(entries: entries) { [weak alert] count in
            if let button = alert?.buttons.last { update(button, count: count) }
        }
        alert.accessoryView = preview.view
        return confirmDestructiveClose(alert, confirmTitle: "Close", prepare: { update($0, count: preview.checkedIDs.count) })
            ? preview.checkedIDs : []
    }
}
