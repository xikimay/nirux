import AppKit

// MARK: - Worktree Cleanup

/// "Clean Up Worktree…" in a workspace's ⋯ menu and "Clean Up Merged
/// Worktrees…" in the palette. `WorktreeCleanup` runs the checks and the
/// git commands; this side finds the workspaces open in each worktree and
/// the agents and editors inside it, confirms, and closes the workspaces
/// before git runs.
extension NiruxShellView {
    /// The worktree a workspace's folder belongs to: the nearest folder up
    /// from `cwd` whose `.git` file points into a repository's `worktrees`
    /// (a linked worktree's). `cwd` itself when it's gone: only the
    /// workspace is left to close, even inside a worktree that's still
    /// there (it may have been a worktree of its own). Nil in a main
    /// checkout, a submodule or outside git. Reads a few files, so the
    /// sidebar can ask while building its menu.
    nonisolated static func worktreeCleanupPath(forCwd cwd: String) -> String? {
        guard cwd.hasPrefix("/") else { return nil }
        let path = URL(fileURLWithPath: cwd).standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: path) else { return path }
        return linkedWorktree(holding: path)?.root
    }

    /// The linked worktree holding `folder`, which exists: the nearest
    /// folder up whose `.git` file points into a repository's `worktrees`,
    /// with that git dir, absolute. Nil in a main checkout, a submodule or
    /// outside git. Paths as given: resolve `folder` first to compare.
    nonisolated static func linkedWorktree(holding folder: String) -> (root: String, gitDir: String)? {
        var url = URL(fileURLWithPath: folder)
        while true {
            let gitPath = url.appendingPathComponent(".git").path
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory) {
                guard !isDirectory.boolValue, let contents = try? String(contentsOfFile: gitPath, encoding: .utf8),
                      let gitDir = worktreeGitDir(contents: contents, root: url.path)
                else { return nil }
                return (url.path, gitDir)
            }
            let parent = url.deletingLastPathComponent()
            guard url.path != "/", parent.path != url.path else { return nil }
            url = parent
        }
    }

    /// A `.git` file's `gitdir: …/worktrees/<id>`, as `git worktree add`
    /// writes it (maybe relative to the worktree); a submodule's points into
    /// `modules` instead.
    nonisolated static func worktreeGitDir(contents: String, root: String) -> String? {
        guard contents.hasPrefix("gitdir: ") else { return nil }
        var target = contents.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        if !target.hasPrefix("/") { target = (root as NSString).appendingPathComponent(target) }
        let components = target.split(separator: "/")
        return components.count >= 2 && components[components.count - 2] == "worktrees" ? target : nil
    }

    /// The card menu's "Clean Up Worktree…": suggested once the card shows
    /// the pull request merged, or with the folder gone. Still offered
    /// before that, lower: the card of an inactive workspace never learns
    /// that its pull request merged (pull requests aren't saved, nor
    /// refreshed for inactive workspaces), and the checks find out.
    func worktreeCleanupOffer(workspaceIndex: Int) -> WorktreeCleanupMenuOffer? {
        guard let path = worktreeCleanupPath(workspaceIndex: workspaceIndex) else { return nil }
        let isSuggested = !FileManager.default.fileExists(atPath: path) || mergedCleanupOffer(workspaceIndex: workspaceIndex) != nil
        return isSuggested ? .suggested : .available
    }

    /// What "Clean Up Worktree…" would clean up for this workspace. Never
    /// a folder a kept agent works in: it goes on there.
    func worktreeCleanupPath(workspaceIndex: Int) -> String? {
        guard let path = worktreePath(workspaceIndex: workspaceIndex), !keptAgentWorks(in: path) else { return nil }
        return path
    }

    /// The worktree this workspace works in. Never a task without a
    /// repository: its folder is the user's, gone or not.
    func worktreePath(workspaceIndex: Int) -> String? {
        guard let workspace = workspaces[safe: workspaceIndex], !workspace.isClosing, !workspace.mustVerifyMissionFolder,
              !workspace.isFolderTask, !workspace.isWaitingTask, !workspace.isThreadOnly else { return nil }
        return Self.worktreeCleanupPath(forCwd: workspace.cwd)
    }

    /// The card's "merged · Clean up": the ⋯ menu's offer, once the card
    /// shows the pull request merged. That pull request is the focused
    /// folder's branch's, while the clean-up removes the worktree of the
    /// workspace's folder: offered only when they are the same worktree,
    /// still on disk. Asked on every sidebar refresh, so the files are
    /// read only for a merged one.
    func mergedCleanupOffer(workspaceIndex: Int) -> MergedCleanupOffer? {
        guard let workspace = workspaces[safe: workspaceIndex],
              let pullRequest = workspace.prInfo, pullRequest.state == .merged, !pullRequest.isDraft,
              let repositoryRoot = workspace.gitContext?.identity.repositoryRoot,
              let path = worktreeCleanupPath(workspaceIndex: workspaceIndex),
              FileManager.default.fileExists(atPath: path)
        else { return nil }
        let key = path.comparablePath
        guard repositoryRoot.comparablePath == key else { return nil }
        return worktreeCleanupsInFlight.contains(key) ? .inProgress : .available
    }

    // MARK: Candidates

    /// Every workspace open at `path` or below it, with the agents closing
    /// them would end; agents of other workspaces running inside the
    /// folder; unsaved editors among them or on a file in it. Not
    /// inspected yet.
    func worktreeCleanupCandidate(path: String, snapshot: ProcessSnapshot = ProcessSnapshot()) -> WorktreeCleanupCandidate {
        let isInside = Self.containment(in: path)
        let open = workspaces.filter { !$0.isClosing }
        let members = worktreeMembers(path)
        let memberIDs = Set(members.map(\.id))
        var foreignAgents: [String] = []
        var unsavedEditors: [String] = []
        for workspace in open {
            let isMember = memberIDs.contains(workspace.id)
            if workspace.columns.contains(where: { column in
                guard let unsaved = column.editorColumn?.unsavedPaths, !unsaved.isEmpty else { return false }
                return isMember || unsaved.contains { isInside($0) }
            }) {
                unsavedEditors.append(workspace.title)
            }
            guard !isMember else { continue }
            // A restored agent not resumed yet resumes in its folder.
            for column in workspace.openColumns where isInside(column.pty?.childCwd ?? column.awaitingResumeDirectory) {
                if let agent = column.liveAgent(snapshot: snapshot) {
                    let name = agent.isPaused ? "\(agent.agent.name) (paused)" : agent.agent.name
                    foreignAgents.append("\(name) in “\(workspace.title)”")
                }
            }
        }
        return WorktreeCleanupCandidate(
            path: path,
            workspaces: members.map { WorktreeCleanupCandidate.Workspace(id: $0.id, title: $0.title, cwd: $0.cwd) },
            agents: members.flatMap { $0.openColumns.compactMap { $0.liveAgent(snapshot: snapshot) } },
            foreignAgents: foreignAgents,
            cloudTasks: members.filter { cloudHolds($0) }.map(\.title),
            leads: members.filter(\.isLead).map { lead in profiles.first { $0.id == lead.profileID }?.name ?? lead.title },
            keptAgents: members.filter(\.isResident).map(\.title),
            unsavedEditors: unsavedEditors,
            inspection: nil,
            hasImportedWorkspace: members.contains(where: \.isImported)
        )
    }

    /// One candidate per worktree, or missing folder, that a workspace in
    /// any space is open in, in sidebar order. Not the folder of a task
    /// without a repository, nor one a kept agent works in.
    func worktreeCleanupCandidates() -> [WorktreeCleanupCandidate] {
        let snapshot = ProcessSnapshot()
        var candidates: [WorktreeCleanupCandidate] = []
        var covered: Set<String> = []
        for workspace in workspaces where !workspace.isClosing && !workspace.isFolderTask && !workspace.isWaitingTask && !workspace.isThreadOnly
            && !covered.contains(workspace.id) {
            guard let path = Self.worktreeCleanupPath(forCwd: workspace.cwd), !keptAgentWorks(in: path) else { continue }
            let candidate = worktreeCleanupCandidate(path: path, snapshot: snapshot)
            covered.formUnion(candidate.workspaceIDs)
            candidates.append(candidate)
        }
        return candidates
    }

    /// Workspaces, agents and editors read again, keeping the inspection:
    /// the confirmation must list what closing kills right now.
    private func refreshed(_ candidate: WorktreeCleanupCandidate, snapshot: ProcessSnapshot) -> WorktreeCleanupCandidate {
        var current = worktreeCleanupCandidate(path: candidate.path, snapshot: snapshot)
        current.inspection = candidate.inspection
        return current
    }

    /// Whether a path is `root` or inside it, symlinks resolved.
    nonisolated static func containment(in root: String) -> (String?) -> Bool {
        let resolvedRoot = root.comparablePath
        return { candidate in
            guard let candidate else { return false }
            // The Project Board places workspaces by the same rule.
            return candidate.comparablePath.isInside(resolvedRoot)
        }
    }

    /// An agent the user keeps is open at `path` or below it: nothing
    /// offers to clean that folder up.
    func keptAgentWorks(in path: String) -> Bool {
        let isInside = Self.containment(in: path)
        return workspaces.contains { $0.isResident && !$0.isClosing && isInside($0.cwd) }
    }

    /// The workspaces open at `path` or below it.
    func worktreeMembers(_ path: String) -> [WorkspaceState] {
        let isInside = Self.containment(in: path)
        return workspaces.filter { !$0.isClosing && !$0.isWaitingTask && !$0.isThreadOnly && isInside($0.cwd) }
    }

    // MARK: Single workspace

    /// The ⋯ menu's "Clean Up Worktree…": check, then say why not or
    /// confirm exactly what goes. Nothing is deleted without that click.
    func requestWorktreeCleanup(workspaceIndex: Int) {
        guard let path = worktreeCleanupPath(workspaceIndex: workspaceIndex) else { return }
        requestWorktreeCleanup(path: path)
    }

    /// The same for a worktree named by its folder, which may have no
    /// workspace: the Project Board's "Clean Up…".
    func requestWorktreeCleanup(path: String) {
        let key = path.comparablePath
        guard worktreeCleanupsInFlight.insert(key).inserted else {
            return showToast("A clean-up of this worktree is already in progress")
        }
        // A task that starts in a subfolder gets its handover there, and
        // Claude Code its local settings. (The candidate, with its process
        // snapshot, is built once the checks are back.)
        let (agentFolders, tools) = (worktreeMembers(path).map(\.cwd), worktreeCleanupTools())
        Self.offMain({ WorktreeCleanup.inspect(path: path, agentFolders: agentFolders, tools: tools) }) { [weak self] inspection in
            guard let self else { return }
            var candidate = self.worktreeCleanupCandidate(path: path)
            candidate.inspection = inspection
            self.presentWorktreeCleanup(candidate) { [weak self] in
                self?.worktreeCleanupsInFlight.remove(key)
            }
        }
    }

    /// `work` off the main thread, then `done` on it with what it gave.
    nonisolated static func offMain<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value, then done: @escaping @MainActor @Sendable (Value) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let value = work()
            DispatchQueue.main.async { done(value) }
        }
    }

    private func presentWorktreeCleanup(
        _ candidate: WorktreeCleanupCandidate, completion: @escaping @MainActor @Sendable () -> Void
    ) {
        switch candidate.availability {
        case .checking:
            completion()
        case .blocked(let problems):
            offerToCloseOnly(candidate, message: "Can’t clean up \(candidate.title)", lines: problems)
            completion()
        case .notMerged(let reason):
            offerToCloseOnly(
                candidate, message: "\(candidate.title) isn’t merged yet", lines: candidate.report?.problems ?? [reason]
            )
            completion()
        case .closeOnly:
            if confirmDestructiveClose(
                message: "The folder of “\(candidate.workspaces.first?.title ?? candidate.title)” is gone",
                details: candidate.closeOnlyLines(),
                confirmTitle: "Close Workspace"
            ) {
                let kept = closeWorkspaces(of: candidate)
                if !kept.isEmpty { showKeptOpenNotice(kept, of: candidate) }
                offerToCopy(from: [candidate])
            }
            completion()
        case .ready(let plan, _):
            guard confirmDestructiveClose(
                message: "Clean up worktree “\(plan.branch)”?",
                details: candidate.confirmationLines(for: plan),
                confirmTitle: "Clean Up"
            ) else { return completion() }
            executeWorktreeCleanup(plan, of: candidate, as: clickedCleanup(plan, of: candidate)) { [weak self] outcome in
                defer { completion() }
                guard let self, let outcome else { return }
                self.reportWorktreeCleanup(outcome, of: candidate, plan: plan)
                self.offerToCopy(from: [candidate])
            }
        }
    }

    /// Says why the worktree stays, and closes its workspaces all the same if
    /// the user wants: not one that closes only elsewhere (a Lead, a kept
    /// agent, an online task).
    func offerToCloseOnly(_ candidate: WorktreeCleanupCandidate, message: String, lines: [String]) {
        let open = worktreeWorkspaces(of: candidate)
        guard !open.isEmpty, candidate.leads.isEmpty, candidate.keptAgents.isEmpty, candidate.cloudTasks.isEmpty else {
            return showWorktreeCleanupNotice(message: message, lines: lines)
        }
        guard confirmDestructiveClose(message: message, details: lines + candidate.closeAnywayLines(), confirmTitle: "Close Workspace Only")
        else { return }
        afterUnsavedEdits(in: open.flatMap(\.openColumns)) { [weak self] in
            self?.closeWorkspaces(open, of: candidate)
            self?.offerToCopy(from: [candidate])
        }
    }

    /// Text the prompts of those whose workspaces closed held.
    func offerToCopy(from candidates: [WorktreeCleanupCandidate]) {
        let open = Set(workspaces.filter { !$0.isClosing }.map(\.id))
        offerToCopy(candidates.filter { !open.isSuperset(of: $0.workspaceIDs) }.flatMap(\.agents).compactMap(\.unsent))
    }

    private func clickedCleanup(_ plan: WorktreeCleanup.Plan, of candidate: WorktreeCleanupCandidate) -> OwnAct {
        let task = workspaces.first { $0.id == candidate.workspaces.first?.id }
        // One no workspace has open is its repository's space's.
        let repository = plan.worktree.mainCheckout.comparablePath
        let space = task?.profileID ?? profiles.first { $0.anchors.contains { $0.folder?.comparablePath == repository } }?.id
        return OwnAct(cleaningUp: plan, title: task?.title, workspaceID: task?.id, spaceID: space ?? activeProfileID, call: nil)
    }

    /// Runs `plan` off the main thread once nothing runs in the worktree
    /// (see `closeWorkspacesBeforeCleanup`), its Explain stopped meanwhile.
    /// A change since the check stops it before any workspace closes.
    /// `done` comes on the main thread, with nil once the shell is gone.
    func executeWorktreeCleanup(
        _ plan: WorktreeCleanup.Plan, of candidate: WorktreeCleanupCandidate, as act: OwnAct,
        done: @escaping @MainActor @Sendable (CleanupOutcome?) -> Void
    ) {
        let tools = worktreeCleanupTools()
        Self.offMain({ WorktreeCleanup.recheck(plan, tools: tools) }) { [weak self] recheck in
            guard self != nil else { return done(nil) }
            if case .failure(let changed) = recheck { return done(CleanupOutcome(succeeded: false, message: changed.message, keptOpen: [])) }
            Self.stoppingExplains(in: plan.worktree.path) { [weak self] resumeExplains in
                guard let self else { resumeExplains(); return done(nil) }
                self.closeWorkspacesBeforeCleanup(of: candidate) { [weak self] stop, closedAny in
                    let closed = closedAny ? "\nIts workspaces were closed." : ""
                    guard self != nil, stop == nil else {
                        resumeExplains()
                        return done(stop.map { CleanupOutcome(succeeded: false, message: $0 + closed, keptOpen: []) })
                    }
                    Self.offMain({
                        act.noting({ WorktreeCleanup.execute(plan, tools: tools) }, isDone: { if case .failed = $0 { false } else { true } })
                    }) { [weak self] execution in
                        resumeExplains()
                        done(self?.finishWorktreeCleanup(execution, of: candidate, plan: plan, closed: closed))
                    }
                }
            }
        }
    }

    /// Closes the worktree's workspaces, as confirmed, before git runs: git
    /// deletes the ignored files it finds, so nothing may write there any
    /// more (close_task waits the same way). Then waits for their terminals'
    /// processes, those of workspaces already closing, and any process
    /// working in the folder (one that outlived a stopped clean-up, say).
    /// `then` gets why the clean-up stops, or nil, and whether any
    /// workspace closed.
    private func closeWorkspacesBeforeCleanup(
        of candidate: WorktreeCleanupCandidate, then: @escaping @MainActor @Sendable (_ stop: String?, _ closedAny: Bool) -> Void
    ) {
        let open = worktreeWorkspaces(of: candidate)
        let confirmed = Set(candidate.workspaceIDs)
        if let opened = open.first(where: { !confirmed.contains($0.id) }) {
            return then("“\(opened.title)” was opened in the folder since the check. Nothing was deleted.", false)
        }
        let unsaved = open.filter { Self.holdsUnsavedEdits($0) }
        guard unsaved.isEmpty else {
            let titles = WorktreeCleanupCandidate.quotedList(unsaved.map(\.title))
            return then("Unsaved editor changes in \(titles). Nothing was deleted.", false)
        }
        let snapshot = ProcessSnapshot()
        // A failed read sees no process at all.
        guard !snapshot.isEmpty else { return then("Nirux couldn't read the running processes. Nothing was deleted.", false) }
        let terminals = worktreeWorkspaces(of: candidate, closingToo: true).flatMap(\.columns).compactMap(\.pty)
        let processes = terminals.compactMap(\.shellPID).flatMap { snapshot.tree(of: $0) }
        closeWorkspaces(of: candidate)
        // Now, not when its terminals are freed: the wait needs them gone.
        terminals.forEach { $0.hangUp() }
        let closedAny = !open.isEmpty
        Self.waitForExit(processes, workingIn: candidate.path.comparablePath) { [weak self] stillRunning in
            guard stillRunning.isEmpty else {
                let names = stillRunning.joined(separator: ", ")
                return then("Still running after \(Int(Self.exitTimeout)) s: \(names). Nothing was deleted.", closedAny)
            }
            let opened = self?.worktreeWorkspaces(of: candidate).first
            then(opened.map { "“\($0.title)” was opened in the folder meanwhile. Nothing was deleted." }, closedAny)
        }
    }

    /// Clean Up deletes the branch's review file once the branch is gone:
    /// an Explain of the worktree must not end after and create it again.
    /// `body` runs once the worktree's Explain is stopped, and gets the
    /// closure that lets the worktree take Explain runs again.
    static func stoppingExplains(
        in worktree: String, queue: ExplainQueue = .shared,
        _ body: @escaping @MainActor (_ resume: @escaping @MainActor () -> Void) -> Void
    ) {
        let key = ExplainQueue.worktreeKey(worktree)
        queue.stop(worktree: key) {
            body { queue.resume(worktree: key) }
        }
    }

    private func reportWorktreeCleanup(_ outcome: CleanupOutcome, of candidate: WorktreeCleanupCandidate, plan: WorktreeCleanup.Plan) {
        if !outcome.succeeded {
            showWorktreeCleanupNotice(message: "Clean-up of \(plan.branch) stopped", lines: [outcome.message])
        }
        if !outcome.keptOpen.isEmpty { showKeptOpenNotice(outcome.keptOpen, of: candidate) }
    }

    struct CleanupOutcome {
        let succeeded: Bool
        let message: String
        /// Workspaces left open for their unsaved editors.
        let keptOpen: [String]
    }

    /// Closes any workspace opened in the folder since, once it is gone,
    /// and words the result; `closed` notes a failure's closed workspaces.
    private func finishWorktreeCleanup(
        _ execution: WorktreeCleanup.Execution, of candidate: WorktreeCleanupCandidate, plan: WorktreeCleanup.Plan, closed: String
    ) -> CleanupOutcome {
        defer { expireProjectBoardWorktrees() }
        switch execution {
        case .cleaned(let forced, let trashFolder):
            let kept = closeWorkspaces(of: candidate)
            var message = "Folder and branch \(plan.branch) deleted"
            if forced { message += " (squash merge: -D)" }
            if let trashFolder { message += ", leftovers in the Trash (“\(trashFolder)”)" }
            return CleanupOutcome(succeeded: true, message: message, keptOpen: kept)
        case .branchKept(let reason, let trashFolder):
            let kept = closeWorkspaces(of: candidate)
            let trashNote = trashFolder.map { "\nIts leftovers are in the Trash (“\($0)”)." } ?? ""
            return CleanupOutcome(succeeded: false, message: reason + trashNote, keptOpen: kept)
        case .failed(let reason):
            return CleanupOutcome(succeeded: false, message: reason + closed, keptOpen: [])
        }
    }

    // MARK: Bulk

    /// The palette's "Clean Up Merged Worktrees…".
    func showWorktreeCleanupPanel() {
        guard let window else { return }
        if let panel = worktreeCleanupPanel {
            panel.focus()
            return
        }
        let panel = WorktreeCleanupPanel()
        worktreeCleanupPanel = panel
        // gh and git per worktree, a few at a time.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        panel.onCleanUp = { [weak self, weak panel] selected in
            guard let self, let panel else { return }
            self.confirmBulkWorktreeCleanup(selected, in: panel)
        }
        panel.onDismiss = { [weak self, weak panel] in
            queue.cancelAllOperations()
            guard let self else { return }
            if self.worktreeCleanupPanel === panel { self.worktreeCleanupPanel = nil }
            self.offerToCopy(from: panel?.candidates ?? [])
            self.focusActiveTerminal(in: self.window)
        }
        let candidates = worktreeCleanupCandidates()
        panel.show(attachedTo: window, candidates: candidates)
        for candidate in candidates { inspectForPanel(candidate, panel: panel, queue: queue) }
        // Workspaces in a main checkout lead to its worktrees too.
        let otherFolders = Set(workspaces.filter { !$0.isClosing }.map(\.cwd))
            .filter { Self.worktreeCleanupPath(forCwd: $0) == nil }
        for folder in otherFolders { addUnopenedWorktrees(listedFrom: folder, to: panel, queue: queue) }
    }

    /// Runs `work` on `queue`, never on the main actor. A closure written
    /// inside this `@MainActor` view and passed straight to `addOperation`
    /// was compiled as `@MainActor @Sendable` by the Swift 6.1 toolchain
    /// that builds the nightly (Xcode 16.4), even though the SDK marks that
    /// block Sendable, and Swift 6 trapped when the queue ran it off the
    /// main thread. Swift 6.2 does not, so local runs can't show it. Taking
    /// the closure through this nonisolated function's `@Sendable`
    /// parameter keeps it nonisolated on both toolchains. Don't read
    /// "Sendable" on an imported callback as a guarantee.
    nonisolated private static func runOffMain(on queue: OperationQueue, _ work: @escaping @Sendable () -> Void) {
        queue.addOperation(work)
    }

    private func inspectForPanel(_ candidate: WorktreeCleanupCandidate, panel: WorktreeCleanupPanel, queue: OperationQueue) {
        let path = candidate.path
        let agentFolders = candidate.agentFolders
        let tools = worktreeCleanupTools()
        Self.runOffMain(on: queue) {
            let inspection = WorktreeCleanup.inspect(path: path, agentFolders: agentFolders, tools: tools)
            DispatchQueue.main.async { @MainActor [weak self, weak panel] in
                guard let self, let panel else { return }
                panel.update(path: path, inspection: inspection)
                if case .inspected(let report) = inspection {
                    self.addUnopenedWorktrees(listedFrom: report.worktree.mainCheckout, to: panel, queue: queue)
                }
            }
        }
    }

    /// Worktrees of the repository `directory` is in that no workspace is
    /// open in: listed too, since they are the stale ones, but never
    /// preselected.
    private func addUnopenedWorktrees(listedFrom directory: String, to panel: WorktreeCleanupPanel, queue: OperationQueue) {
        guard panel.markFolderScanned(directory) else { return }
        let tools = worktreeCleanupTools()
        Self.runOffMain(on: queue) {
            let listing = WorktreeCleanup.worktreeListing(in: directory, tools: tools) ?? []
            // The first entry is the main checkout; a folder already gone
            // is for `git worktree prune`, not for this.
            let paths = listing.dropFirst().map(\.path).filter { $0.realPath != nil }
            let repository = listing.first.map(\.path.comparablePath)
            DispatchQueue.main.async { @MainActor [weak self, weak panel] in
                guard let self, let panel, panel.acceptsNewRows,
                      let repository, panel.markRepositoryScanned(repository)
                else { return }
                let snapshot = ProcessSnapshot()
                for path in paths where !panel.contains(comparablePath: path.comparablePath) && !self.keptAgentWorks(in: path) {
                    let candidate = self.worktreeCleanupCandidate(path: path, snapshot: snapshot)
                    panel.append(candidate)
                    self.inspectForPanel(candidate, panel: panel, queue: queue)
                }
            }
        }
    }

    private func confirmBulkWorktreeCleanup(_ selected: [WorktreeCleanupCandidate], in panel: WorktreeCleanupPanel) {
        let snapshot = ProcessSnapshot()
        let current = selected.map { refreshed($0, snapshot: snapshot) }
        current.forEach(panel.replace)
        let runnable = current.filter(WorktreeCleanupPanel.isSelectable)
        guard !runnable.isEmpty else { return }
        let count = runnable.count
        panel.isConfirming = true
        let confirmed = confirmDestructiveClose(
            message: count == 1 ? "Clean up 1 worktree?" : "Clean up \(count) worktrees?",
            details: WorktreeCleanupCandidate.summaryLines(for: runnable),
            confirmTitle: "Clean Up"
        )
        panel.isConfirming = false
        guard confirmed else { return }
        panel.beginRun()
        // Every worktree's Explain stops now, not when its row comes: one
        // waiting behind another's would start meanwhile, and be paid for
        // in vain. Each row still waits for its own to end.
        let worktrees = runnable.compactMap { candidate -> String? in
            if case .ready(let plan, _) = candidate.availability { return ExplainQueue.worktreeKey(plan.worktree.path) }
            return nil
        }
        for worktree in worktrees { ExplainQueue.shared.stop(worktree: worktree) {} }
        runWorktreeCleanups(runnable[...], in: panel) {
            for worktree in worktrees { ExplainQueue.shared.resume(worktree: worktree) }
        }
    }

    /// One after the other, reporting on each row; a failure stops only
    /// that worktree, whose row keeps git's output. Stop ends the run
    /// after the worktree in progress.
    private func runWorktreeCleanups(
        _ queue: ArraySlice<WorktreeCleanupCandidate>, in panel: WorktreeCleanupPanel, finished: @escaping @MainActor () -> Void
    ) {
        guard let candidate = queue.first else {
            finished()
            return panel.finishRun()
        }
        let rest = queue.dropFirst()
        guard !panel.stopRequested else {
            for skipped in queue { panel.setResult(.skipped("Not run: stopped"), for: skipped.path) }
            finished()
            return panel.finishRun()
        }
        panel.setResult(.running, for: candidate.path)
        switch candidate.availability {
        case .closeOnly:
            let kept = closeWorkspaces(of: candidate)
            panel.setResult(kept.isEmpty ? .done("Workspace closed") : .skipped(Self.keptOpenText(kept)), for: candidate.path)
            runWorktreeCleanups(rest, in: panel, finished: finished)
        case .ready(let plan, _):
            guard !keptAgentWorks(in: candidate.path) else {
                panel.setResult(.skipped("Not run: an agent you keep works there"), for: candidate.path)
                return runWorktreeCleanups(rest, in: panel, finished: finished)
            }
            // A "Clean Up Worktree…" of the same folder may still be running.
            let key = candidate.path.comparablePath
            guard worktreeCleanupsInFlight.insert(key).inserted else {
                panel.setResult(.skipped("Not run: another clean-up of it is in progress"), for: candidate.path)
                return runWorktreeCleanups(rest, in: panel, finished: finished)
            }
            executeWorktreeCleanup(plan, of: candidate, as: clickedCleanup(plan, of: candidate)) { [weak self, weak panel] outcome in
                guard let self, let outcome else { return finished() }
                self.worktreeCleanupsInFlight.remove(key)
                guard let panel else { return finished() }
                let keptNote = outcome.keptOpen.isEmpty ? "" : ". \(Self.keptOpenText(outcome.keptOpen))"
                panel.setResult(
                    outcome.succeeded ? .done(outcome.message + keptNote) : .failed(outcome.message + keptNote),
                    for: candidate.path
                )
                self.runWorktreeCleanups(rest, in: panel, finished: finished)
            }
        case .checking, .notMerged, .blocked:
            panel.setResult(.skipped("Not run: no longer ready"), for: candidate.path)
            runWorktreeCleanups(rest, in: panel, finished: finished)
        }
    }

    // MARK: Closing

    /// Closes `worktreeWorkspaces`, without asking again. One with an
    /// editor holding unsaved changes stays open, its buffer the only copy
    /// left; their titles are returned. Nirux keeps one workspace open: a
    /// fresh one in the space's default folder (the home folder when there
    /// is none, or it is in the candidate's) takes over if none would be
    /// left.
    @discardableResult
    func closeWorkspaces(of candidate: WorktreeCleanupCandidate) -> [String] {
        let affected = worktreeWorkspaces(of: candidate)
        let kept = affected.filter { Self.holdsUnsavedEdits($0) }
        closeWorkspaces(affected.filter { workspace in !kept.contains { $0 === workspace } }, of: candidate)
        return kept.map(\.title)
    }

    private func closeWorkspaces(_ closing: [WorkspaceState], of candidate: WorktreeCleanupCandidate) {
        guard !closing.isEmpty else { return }
        if workspaceStore.remainingWorkspaceCount <= closing.count {
            // Never in the folder going away.
            let folder = defaultFolder(forSpace: workspaceStore.targetProfileID(for: nil))
            addWorkspace(cwd: Self.containment(in: candidate.path)(folder) ? sideEffects.homeDirectory() : folder)
        }
        // The selected one last: its successor is then picked among the
        // workspaces left, in one hop.
        let selected = activeWorkspace
        let selectedLast = closing.filter { $0 !== selected } + closing.filter { $0 === selected }
        for workspace in selectedLast {
            guard let index = workspaces.firstIndex(where: { $0 === workspace }) else { continue }
            closeWorkspace(at: index)
        }
        // After the close animation takes them out of the store.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.saveState()
        }
    }

    /// The workspaces open in the candidate's folder: those confirmed, and
    /// any opened there since; `closingToo`, those closing as well.
    func worktreeWorkspaces(of candidate: WorktreeCleanupCandidate, closingToo: Bool = false) -> [WorkspaceState] {
        let isInside = Self.containment(in: candidate.path)
        let ids = Set(candidate.workspaceIDs)
        return workspaces.filter { (closingToo || !$0.isClosing) && (ids.contains($0.id) || isInside($0.cwd)) }
    }

    private static func holdsUnsavedEdits(_ workspace: WorkspaceState) -> Bool {
        workspace.columns.contains { !($0.editorColumn?.unsavedPaths.isEmpty ?? true) }
    }

    static func keptOpenText(_ titles: [String]) -> String {
        "Kept open for unsaved editor changes: \(WorktreeCleanupCandidate.quotedList(titles))"
    }

    func showKeptOpenNotice(_ titles: [String], of candidate: WorktreeCleanupCandidate) {
        let kept = worktreeWorkspaces(of: candidate)
        let snapshot = ProcessSnapshot()
        let agents = kept.flatMap(\.openColumns).compactMap { $0.liveAgent(snapshot: snapshot) }
        guard confirmDestructiveClose(
            message: "Some workspaces stayed open",
            details: [Self.keptOpenText(titles) + ". Their folder is gone: save the changes elsewhere, or close and lose them."]
                + (agents.isEmpty ? [] : [WorkspaceClosePolicy.agentDetail(agents, closing: kept.count == 1 ? "workspace" : "workspaces")]),
            confirmTitle: "Close Without Saving"
        ) else { return }
        closeWorkspaces(kept.filter { !$0.isClosing }, of: candidate)
    }

    func showWorktreeCleanupNotice(message: String, lines: [String]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        runModal(alert)
    }
}
