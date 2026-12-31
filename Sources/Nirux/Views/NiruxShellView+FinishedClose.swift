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
            let cwd = repo.cwd
            let checkout = GitDetect.observe(at: cwd, startFolder: cwd, timeout: 5)
            if case .observed(let context) = checkout { (branch, head) = (context.branchName, context.identity.head) }
            guard !repo.folderWasNotSaved else { return }
            switch checkout {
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

    private struct FinishedCandidate {
        let entry: FinishedClosePreview.Entry
        /// What closing it ends or drops, besides a session at rest.
        let losses: [String]
        let missing: Set<String>
        let work: FinishedWork
        let files: [String: AgentConversationFile]

        /// Still what the user agreed to in `shown`: a task at rest hasn't
        /// changed, and one closed anyway has nothing more to lose. Text
        /// typed since is no change.
        func isAsAgreed(in shown: Self) -> Bool {
            if !shown.losses.isEmpty || shown.work.refusal != nil { return Set(losses).isSubset(of: shown.losses) }
            return losses.isEmpty && entry.detail == shown.entry.detail && work == shown.work && files == shown.files
        }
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
            let onScreen = self.activeWorkspace?.id
            // The one on screen last: the next to show is then none of those closing.
            let ordered = selected.filter { $0.entry.id != onScreen } + selected.filter { $0.entry.id == onScreen }
            self.closeCheckedTasks(ordered[...], order: self.workspaces.map(\.id), closed: [], unsent: [], notices: [])
        }
    }

    private func closeCheckedTasks(
        _ pending: ArraySlice<FinishedCandidate>, order: [String], closed: [ClosedFinishedTask], unsent: [UnsentText], notices: Set<String>
    ) {
        guard let next = pending.first else {
            inspectingFinishedTasks = false
            if closed.isEmpty { offerToCopy(unsent) } else { offerFinishedCloseUndo(closed, order: order, unsent: unsent) }
            if !notices.isEmpty { showToast(notices.sorted().joined(separator: " ")) }
            return
        }
        inspectFinishedTasks([next.entry.id]) { [weak self] checked, snapshot in
            guard let self else { return }
            let goOn = { (saved: ClosedFinishedTask?, text: [UnsentText], notice: String?) in
                self.closeCheckedTasks(pending.dropFirst(), order: order, closed: closed + [saved].compactMap(\.self), unsent: unsent + text,
                    notices: notices.union([notice].compactMap(\.self)))
            }
            let changed = "Tasks that changed during the preview stayed open."
            guard let now = checked.first, now.isAsAgreed(in: next), let task = self.workspaces.first(where: { $0.id == next.entry.id }) else {
                return goOn(nil, [], checked.first?.work.githubUnavailable == true ? "Couldn’t check GitHub. Try again." : changed)
            }
            self.afterUnsavedEdits(in: task.openColumns, {
                guard !task.isClosing else { return goOn(nil, [], nil) }
                // An agent may have started work under the question, or while a save landed.
                let snapshot = ProcessSnapshot()
                let losses = self.finishedCloseLosses(
                    task, snapshot: snapshot, merged: now.work.mergedAtHead, files: now.files, missing: now.missing
                )
                guard Set(losses).isSubset(of: next.losses) else { return goOn(nil, [], changed) }
                let unsent = task.openColumns.compactMap { $0.liveAgent(snapshot: snapshot)?.unsent }
                let saved = self.captureFinishedTask(task, snapshot: snapshot, branch: now.work.branch, head: now.work.head, files: now.files)
                guard self.endFollowedMissions(of: task, closingToo: Set(pending.map(\.entry.id))) else {
                    return goOn(nil, [], "Couldn’t save Mission completion. The affected tasks stayed open.")
                }
                self.keepOneOpen(besides: task)
                guard let index = self.workspaces.firstIndex(where: { $0 === task }) else { return goOn(nil, [], nil) }
                self.closeWorkspace(at: index, refocusing: task === self.activeWorkspace)
                guard task.isClosing else { return goOn(nil, [], changed) }
                task.columns.forEach { $0.pty?.hangUp() }
                goOn(saved, unsent, saved == nil ? "“\(task.title)” closed without Undo: its folder is gone." : nil)
            }, orStay: { goOn(nil, [], "Tasks with unsaved editor changes stayed open.") })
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
                let losses = self.finishedCloseLosses(task, snapshot: snapshot, merged: read.work.mergedAtHead, files: read.files, missing: read.missing)
                let agents = task.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) }
                guard let entry = FinishedClosePreview.Entry(
                    info, agents: agents, mayHoldCommand: task.openColumns.contains { $0.liveAgent(snapshot: snapshot) == nil && $0.pty?.mayHoldCommand == true },
                    warnings: losses + [read.work.refusal].compactMap(\.self), isLocked: self.cloudHolds(task), verified: read.work.verified
                ) else { return nil }
                return FinishedCandidate(entry: entry, losses: losses, missing: read.missing, work: read.work, files: read.files)
            }
            done(entries, snapshot)
        }
    }

    private func finishedCloseLosses(
        _ task: WorkspaceState, snapshot: ProcessSnapshot, merged: Bool, files: [String: AgentConversationFile], missing: Set<String>
    ) -> [String] {
        if cloudHolds(task) { return ["Nirux Cloud holds it: Resume Here, on its row, brings it back"] }
        var losses = task.mustVerifyMissionFolder ? ["saved before Nirux kept task folders"] : []
        if task === activeWorkspace { losses.append("on screen") }
        if task.columns.contains(where: \.isClosing) { losses.append("one of its columns is closing") }
        if Self.taskTypeCloseRefusal(task) != nil { losses.append("isn't a task: its folder is one of your own") }
        losses += closeObstacles(of: task, snapshot: snapshot, branch: merged ? .merged : .unasked).flatMap(\.losses)
        if task.isResident { losses.append("an agent you keep") }
        if task.cloudJournal != nil { losses.append("its thread on Nirux Cloud ends") }
        losses += workspaces.filter { $0.mergeWaits.contains { $0.awaited.workspaceID == task.id } && $0 !== task }
            .map { "“\($0.title)” waits for its merge" }
        for column in task.openColumns {
            if column.pty?.agentMidTurnExit != nil { losses.append("an interrupted agent still has a session to recover") }
            if let page = column.webViewColumn {
                losses.append(page.isIsolated ? "its private browser session is erased" : "anything typed in its web page is lost")
            }
            let agent = column.liveAgent(snapshot: snapshot)
            if let pty = column.pty, !pty.hasExited, let pid = pty.shellPID {
                let foreground = pty.foregroundProcess(snapshot: snapshot)
                let agentPID = agent != nil && foreground?.interactiveAgent == agent?.agent ? foreground?.instance.pid : nil
                snapshot.firstDescendantName(of: pid, excludingSubtree: agentPID, where: { _ in true }).map { losses.append("\($0) stops") }
            }
            guard let kind = agent?.agent ?? column.deferredAgent?.launch.agent else { continue }
            let session = persistedColumn(column, in: task, snapshot: snapshot).finishedAgentSession
                .flatMap { $0.0 == kind && UUID(uuidString: $0.1) != nil ? $0.1.lowercased() : nil }
            let isFound = session.map { !missing.contains($0) && (kind != .claude && kind != .codex || files[$0]?.agent == kind) } ?? false
            if !isFound { losses.append("Undo can’t reopen its \(kind.name) conversation") }
        }
        return losses.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private func confirmFinishedTasks(_ entries: [FinishedClosePreview.Entry]) -> [String] {
        guard !entries.isEmpty else { return [] }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Close finished tasks?"
        alert.informativeText = "Their folders and branches stay. Only tasks with no work left start checked: check another to close it anyway, "
            + "with what its line names."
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
