import AppKit

extension NiruxShellView {
    private struct LegacyMissionFolder: Equatable, Sendable {
        let branch: String?
        let folders: Set<String>
        let repositories: Set<String>

        func resolve() -> String? {
            guard let branch else { return nil }
            var roots = repositories
            for folder in folders {
                switch GitDetect.observe(at: folder, startFolder: folder, timeout: 2) {
                case .observed(let context): roots.insert(context.identity.resolvedRepositoryRoot)
                case .notRepository: continue
                case .failure: return nil
                }
            }
            var matches = Set<String>()
            for root in roots {
                guard let entries = GitWorktree.checkedList(repoRoot: root, timeout: 2) else { return nil }
                for entry in entries where entry.branch == branch && GitWorktree.isLinkedWorktree(at: entry.path) {
                    if let path = entry.path.realPath { matches.insert(path) }
                }
            }
            return matches.count == 1 ? matches.first : nil
        }
    }

    private func legacyMissionFolder(of task: WorkspaceState) -> LegacyMissionFolder? {
        guard task.mustVerifyMissionFolder else { return nil }
        let store = MissionStore.shared
        let mission = store.ensureLoaded() ? store.missions.first { $0.id == task.missionID && $0.childWorkspaceID == task.id } : nil
        var folders = Set(task.columns.compactMap { $0.restoredColumn?.cwd ?? $0.pty?.childCwd })
        folders.insert(task.cwd)
        if let parent = workspaces.first(where: { $0.id == mission?.parentWorkspaceID }) { folders.insert(parent.taskFolder ?? parent.cwd) }
        let anchors = profiles.first { $0.id == task.profileID }?.anchors ?? []
        let repositories = anchors.compactMap { anchor -> String? in
            if case .gitRepository(let commonDir) = anchor.kind { return commonDir }
            return nil
        }
        return LegacyMissionFolder(branch: mission?.branch, folders: folders, repositories: Set(repositories))
    }

    private struct FinishedRepository: Equatable, Sendable {
        let cwd: String
        let isFolderTask: Bool
        let legacyMission: LegacyMissionFolder?
        let finish: DailyPass.Finish

        var pullRequestNumber: Int? {
            switch finish {
            case .closedUnmerged(let number), .merged(let number): number
            case .resultSent: nil
            }
        }
    }

    private struct FinishedWork: Equatable, Sendable {
        let cwd: String?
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
            if let legacy = repo.legacyMission { cwd = legacy.resolve() }
            else { cwd = repo.cwd }
            guard let cwd else {
                refusal = "Couldn’t verify this Mission’s worktree. Try again."
                return
            }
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
            self.closeCheckedTasks(selected[...], notices: [])
        }
    }

    private func closeCheckedTasks(_ pending: ArraySlice<FinishedCandidate>, notices: Set<String>) {
        guard let next = pending.first else {
            inspectingFinishedTasks = false
            if !notices.isEmpty { showToast(notices.sorted().joined(separator: " ")) }
            return
        }
        inspectFinishedTasks([next.entry.id]) { [weak self] checked in
            guard let self else { return }
            let changed = "Tasks that changed during the preview stayed open."
            if checked.first?.work.githubUnavailable == true {
                return self.closeCheckedTasks(pending.dropFirst(), notices: notices.union(["Couldn’t check GitHub. Try again."]))
            }
            guard next.entry.refusal == nil, checked.first == next,
                  let index = self.workspaces.firstIndex(where: { $0.id == next.entry.id }) else {
                return self.closeCheckedTasks(pending.dropFirst(), notices: notices.union([changed]))
            }
            let task = self.workspaces[index]
            guard self.endFollowedMissions(of: task) else {
                return self.closeCheckedTasks(pending.dropFirst(), notices: notices.union(["Couldn’t save Mission completion. The affected tasks stayed open."]))
            }
            self.closeWorkspace(at: index, refocusing: false)
            self.closeCheckedTasks(pending.dropFirst(), notices: task.isClosing ? notices : notices.union([changed]))
        }
    }

    private func inspectFinishedTasks(_ ids: Set<String>, done: @escaping @MainActor ([FinishedCandidate]) -> Void) {
        let space = activeProfileID
        let targets = workspaces.filter { ids.contains($0.id) && $0.profileID == space }.compactMap { task -> (String, FinishedRepository)? in
            guard let finish = sidebar.lastInfos.first(where: { $0.id == task.id })?.finish else { return nil }
            return (task.id, FinishedRepository(
                cwd: task.cwd, isFolderTask: task.isFolderTask, legacyMission: legacyMissionFolder(of: task), finish: finish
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
            var correctedFolder = false
            let entries: [FinishedCandidate] = reads.compactMap { read in
                guard finished.contains(read.id),
                      let task = self.workspaces.first(where: { $0.id == read.id && $0.cwd == read.repo.cwd && !$0.isClosing }),
                      var info = self.sidebar.lastInfos.first(where: { $0.id == read.id && $0.finish == read.repo.finish })
                else { return nil }
                if read.repo.legacyMission != nil, let folder = read.work.cwd, task.mustVerifyMissionFolder {
                    task.confirmMissionFolder(folder)
                    correctedFolder = true
                }
                if let fresh = read.work.verifiedFinish { info.finish = fresh }
                info.unpushedCommits = read.work.commits
                info.hasUncommittedChanges = !read.work.changes.isEmpty
                let refusal = self.finishedCloseRefusal(task, snapshot: snapshot, merged: read.work.mergedAtHead) ?? read.work.refusal
                guard let entry = FinishedClosePreview.Entry(
                    info, agents: task.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) }, refusal: refusal, verified: read.work.verified
                ) else { return nil }
                return FinishedCandidate(entry: entry, work: read.work)
            }
            if correctedFolder { self.saveState(snapshot: snapshot) }
            done(entries)
        }
    }

    private func finishedCloseRefusal(_ task: WorkspaceState, snapshot: ProcessSnapshot, merged: Bool) -> String? {
        if task.mustVerifyMissionFolder { return "Couldn’t verify this Mission’s worktree. Try again." }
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
        for column in task.openColumns {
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
            guard let agent else { continue }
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
