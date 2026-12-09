import AppKit

extension NiruxShellView {
    private struct FinishedRepository: Equatable, Sendable {
        let cwd: String
        let isFolderTask: Bool
        let branch: String?
        let repository: String?
        let pushedHead: String?
    }

    private struct FinishedWork: Equatable, Sendable {
        var branch: String?
        var head: String?
        var commits = 0
        var dirty = false
        var refusal: String?

        init(_ repo: FinishedRepository) {
            switch GitDetect.observe(at: repo.cwd, startFolder: repo.cwd, timeout: 5) {
            case .notRepository where repo.isFolderTask: return
            case .notRepository, .failure:
                refusal = "The task folder could not be inspected."
            case .observed(let context):
                branch = context.branchName
                head = context.identity.head
                dirty = context.identity.isDirty
                guard let head else { return }
                let sameBranch = context.branch == repo.branch && context.identity.resolvedRepositoryRoot == repo.repository
                guard let count = GitDetect.localCommitCount(at: repo.cwd, head: head, pushedHead: sameBranch ? repo.pushedHead : nil) else {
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

    func closeFinishedTasks() {
        guard !inspectingFinishedTasks, !sidebar.finishedIDs.isEmpty else { return }
        inspectingFinishedTasks = true
        inspectFinishedTasks(sidebar.finishedIDs) { [weak self] candidates in
            guard let self else { return }
            let checked = self.confirmFinishedTasks(candidates.map(\.entry))
            guard !checked.isEmpty else {
                self.inspectingFinishedTasks = false
                return
            }
            self.inspectFinishedTasks(Set(checked)) { [weak self] current in
                guard let self else { return }
                defer { self.inspectingFinishedTasks = false }
                let agreed = candidates.filter { checked.contains($0.entry.id) }
                var closed = 0
                for candidate in current where candidate.entry.refusal == nil && agreed.contains(candidate) {
                    guard let index = self.workspaces.firstIndex(where: { $0.id == candidate.entry.id }) else { continue }
                    self.closeWorkspace(at: index, refocusing: false)
                    if self.workspaces[index].isClosing { closed += 1 }
                }
                if closed < checked.count { self.showToast("Tasks that changed during the preview stayed open.") }
            }
        }
    }

    private func inspectFinishedTasks(_ ids: Set<String>, done: @escaping @MainActor ([FinishedCandidate]) -> Void) {
        let space = activeProfileID
        let targets = workspaces.filter { ids.contains($0.id) && $0.profileID == space }.map { task in
            (task.id, FinishedRepository(
                cwd: task.cwd, isFolderTask: task.isFolderTask, branch: task.gitBranch,
                repository: task.gitContext?.identity.resolvedRepositoryRoot, pushedHead: task.prInfo?.headRefOid
            ))
        }
        Self.offMain({
            targets.map { (id: $0.0, repo: $0.1, work: FinishedWork($0.1)) }
        }) { [weak self] reads in
            guard let self, self.activeProfileID == space else { return done([]) }
            let snapshot = ProcessSnapshot()
            self.updateSidebar(snapshot: snapshot)
            let entries: [FinishedCandidate] = reads.compactMap { read in
                guard self.sidebar.finishedIDs.contains(read.id),
                      let task = self.workspaces.first(where: { $0.id == read.id && $0.cwd == read.repo.cwd && !$0.isClosing }),
                      var info = self.sidebar.lastInfos.first(where: { $0.id == read.id })
                else { return nil }
                info.unpushedCommits = read.work.commits
                info.hasUncommittedChanges = read.work.dirty
                let refusal = self.finishedCloseRefusal(task, snapshot: snapshot) ?? read.work.refusal
                guard let entry = FinishedClosePreview.Entry(
                    info, agents: task.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) }, refusal: refusal
                ) else { return nil }
                return FinishedCandidate(entry: entry, work: read.work)
            }
            done(entries)
        }
    }

    private func finishedCloseRefusal(_ task: WorkspaceState, snapshot: ProcessSnapshot) -> String? {
        if task === activeWorkspace { return "This task is on screen." }
        if let refusal = leadCloseRefusal(of: task, snapshot: snapshot, branch: .unasked) { return refusal }
        if task.isResident { return Self.residentCloseRefusal(task.title) }
        if task.cloudJournal != nil { return "Closing would retire its cloud journal." }
        if workspaces.contains(where: { $0.mergeWaits.contains { $0.awaited.workspaceID == task.id } }) {
            return "Another task is waiting for this task’s merge."
        }
        for column in task.openColumns {
            if column.webViewColumn?.isIsolated == true {
                return "Closing would erase its private browser session."
            }
            guard let agent = column.liveAgent(snapshot: snapshot) else { continue }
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
        alert.informativeText = "Their folders and branches stay. Only tasks with no work left are checked."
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
