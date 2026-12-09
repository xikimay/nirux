import AppKit

extension NiruxShellView {
    private struct FinishedRepository: Equatable, Sendable {
        let cwd: String
        let isFolderTask: Bool
        let branch: String?
        let repository: String?
        let pullRequest: PRInfo?
        let readPullRequest: Bool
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
        var verified = false
        var mergedAtHead = false
        var refusal: String?

        init(_ repo: FinishedRepository, ghPath: String?) {
            switch GitDetect.observe(at: repo.cwd, startFolder: repo.cwd, timeout: 5) {
            case .notRepository where repo.isFolderTask:
                if case .resultSent = repo.finish { verified = true }
                else { refusal = "This folder has no pull request." }
            case .notRepository, .failure:
                refusal = "The task folder could not be inspected."
            case .observed(let context):
                branch = context.branchName
                head = context.identity.head
                guard let files = GitDetect.changedFiles(in: context, startFolder: repo.cwd) else {
                    refusal = "Git could not check for uncommitted changes."
                    return
                }
                changes = files
                let sameBranch = context.branch == repo.branch && context.identity.resolvedRepositoryRoot == repo.repository
                let pr: PRInfo?
                if sameBranch, repo.pullRequest != nil || (repo.readPullRequest && repo.pullRequestNumber == nil) {
                    pr = repo.pullRequest
                } else if context.upstreamRepositoryObservation == .absent {
                    pr = nil
                } else if let gh = ghPath,
                          case .success(_, let found) = PRDetect.fetch(
                            branch: context.branch, ghPath: gh, context: context, timeout: 5, finishedNumber: repo.pullRequestNumber
                          ) {
                    pr = found
                } else {
                    refusal = "Could not verify the pull request for this task’s checkout."
                    return
                }
                switch (repo.finish, pr?.state) {
                case (.merged(let number), .merged?) where pr?.number == number:
                    mergedAtHead = head != nil && pr?.headRefOid == head
                case (.closedUnmerged(let number), .closed?) where pr?.number == number: break
                case (.resultSent, nil): break
                default:
                    refusal = pr?.state == .open ? "This checkout has an open pull request." : "Finish could not be verified for this checkout."
                    return
                }
                verified = true
                guard let head else { return }
                guard let count = GitDetect.localCommitCount(at: repo.cwd, head: head, pushedHead: pr?.headRefOid) else {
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
        inspectFinishedTasks(finished) { [weak self] candidates in
            guard let self else { return }
            let checked = self.confirmFinishedTasks(candidates.map(\.entry))
            guard !checked.isEmpty else {
                self.inspectingFinishedTasks = false
                return
            }
            let selected = candidates.filter { checked.contains($0.entry.id) }
            self.closeCheckedTasks(selected[...], closed: 0, total: selected.count)
        }
    }

    private func closeCheckedTasks(_ pending: ArraySlice<FinishedCandidate>, closed: Int, total: Int) {
        guard let next = pending.first else {
            inspectingFinishedTasks = false
            if closed < total { showToast("Tasks that changed during the preview stayed open.") }
            return
        }
        inspectFinishedTasks([next.entry.id]) { [weak self] checked in
            guard let self else { return }
            var count = closed
            if next.entry.refusal == nil, checked.first == next,
               let index = self.workspaces.firstIndex(where: { $0.id == next.entry.id }),
               self.endFollowedMissions(of: self.workspaces[index]) {
                let task = self.workspaces[index]
                self.closeWorkspace(at: index, refocusing: false)
                if task.isClosing { count += 1 }
            }
            self.closeCheckedTasks(pending.dropFirst(), closed: count, total: total)
        }
    }

    private func inspectFinishedTasks(_ ids: Set<String>, done: @escaping @MainActor ([FinishedCandidate]) -> Void) {
        let space = activeProfileID
        let targets = workspaces.filter { ids.contains($0.id) && $0.profileID == space }.compactMap { task -> (String, FinishedRepository)? in
            guard let finish = sidebar.lastInfos.first(where: { $0.id == task.id })?.finish else { return nil }
            return (task.id, FinishedRepository(
                cwd: task.cwd, isFolderTask: task.isFolderTask, branch: task.gitBranch,
                repository: task.gitContext?.identity.resolvedRepositoryRoot, pullRequest: task.prInfo,
                readPullRequest: task.pullRequestReadAt != nil, finish: finish
            ))
        }
        let ghPath = worktreeCleanupTools().ghPath
        Self.offMain({
            targets.map { (id: $0.0, repo: $0.1, work: FinishedWork($0.1, ghPath: ghPath)) }
        }) { [weak self] reads in
            guard let self, self.activeProfileID == space else { return done([]) }
            let snapshot = ProcessSnapshot()
            self.updateSidebar(snapshot: snapshot)
            let finished = self.sidebar.finishedTaskIDsForClose
            let entries: [FinishedCandidate] = reads.compactMap { read in
                guard finished.contains(read.id),
                      let task = self.workspaces.first(where: { $0.id == read.id && $0.cwd == read.repo.cwd && !$0.isClosing }),
                      var info = self.sidebar.lastInfos.first(where: { $0.id == read.id && $0.finish == read.repo.finish })
                else { return nil }
                info.unpushedCommits = read.work.commits
                info.hasUncommittedChanges = !read.work.changes.isEmpty
                let refusal = self.finishedCloseRefusal(task, snapshot: snapshot, merged: read.work.mergedAtHead) ?? read.work.refusal
                guard let entry = FinishedClosePreview.Entry(
                    info, agents: task.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) }, refusal: refusal, verified: read.work.verified
                ) else { return nil }
                return FinishedCandidate(entry: entry, work: read.work)
            }
            done(entries)
        }
    }

    private func finishedCloseRefusal(_ task: WorkspaceState, snapshot: ProcessSnapshot, merged: Bool) -> String? {
        if task === activeWorkspace { return "This task is on screen." }
        if let refusal = Self.taskTypeCloseRefusal(task) { return refusal }
        if let refusal = leadCloseRefusal(of: task, snapshot: snapshot, branch: merged ? .merged : .unasked) { return refusal }
        if task.isResident { return Self.residentCloseRefusal(task.title) }
        if task.cloudJournal != nil { return "Closing would retire its cloud journal." }
        if workspaces.contains(where: { $0.mergeWaits.contains { $0.awaited.workspaceID == task.id } }) {
            return "Another task is waiting for this task’s merge."
        }
        for column in task.openColumns {
            if column.webViewColumn?.isIsolated == true {
                return "Closing would erase its private browser session."
            }
            if column.webViewColumn != nil { return "Closing may discard unsaved browser form input." }
            guard let agent = column.liveAgent(snapshot: snapshot) else {
                if let pty = column.pty, !pty.hasExited {
                    if let pid = pty.shellPID, let job = snapshot.firstDescendantName(of: pid, where: { _ in true }) {
                        return "A terminal has a job (\(job))."
                    }
                    if pty.hasPromptDraft { return "A terminal may still hold a draft command." }
                }
                continue
            }
            let saved = persistedColumn(column, in: task, snapshot: snapshot)
            let sessionID: String? = switch agent.agent {
            case .claude: saved.claudeSessionID
            case .codex: saved.codexSessionID
            case .grok: saved.grokSessionID
            case .agy: saved.agySessionID
            case .gemini, .opencode: nil
            }
            if sessionID.flatMap(UUID.init(uuidString:)) == nil {
                return "Nirux has no session ID to reopen this \(agent.agent.name) conversation."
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
