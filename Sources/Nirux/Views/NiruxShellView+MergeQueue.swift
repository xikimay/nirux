import AppKit

// MARK: - Merge queue (docs/design/project-board.md, sections 3.6 and 4)

/// The shell owns each project's merge queues, one per repository, so a
/// queue outlives the board that shows it and queues on different
/// repositories run side by side (docs/design/spaces.md, S12). It also tells a
/// queue which agents are busy in a pull request's worktrees, and fans the
/// queue's changes out to the board, the status bar, keep-awake and a quit
/// waiting on it.
extension NiruxShellView {
    /// The project's queue on `repository`, made the first time it is asked
    /// for.
    func mergeQueue(projectID: String, repository: GitHubRepository) -> MergeQueueController {
        let key = MergeQueueKey(projectID: projectID, repository: repository)
        if let existing = mergeQueues[key] { return existing }
        let controller = MergeQueueController(
            projectID: projectID,
            repository: repository,
            client: mergeQueueClient ?? MergeQueue.client(),
            local: MergeQueueLocalAccess(
                folders: { [weak self] in self?.mergeQueueFolders(of: projectID) ?? [] },
                busyAgents: { [weak self] worktrees, allWorktrees in
                    self?.mergeQueueBusyAgents(in: worktrees, allWorktrees: allWorktrees) ?? []
                },
                reviewTasks: { [weak self] in Self.reviewTasks(of: self?.projectWorkspaces(of: projectID) ?? []) },
                triage: { [weak self] run, pullRequest, checks in
                    guard let self, self.ciTriageCenter.isEnabled else { return .off }
                    let request = CITriageInvestigation.Request(
                        run: run, pullRequest: pullRequest, repositoryRoot: nil, isModelAllowed: false,
                        knownFlaky: self.ciTriageCenter.store.knownFlaky(in: run.repository, now: Date().timeIntervalSince1970),
                        redChecks: checks
                    )
                    let center = self.ciTriageCenter
                    let investigate = self.sideEffects.investigateCIFailure
                    // It may wait behind other triages: a train doesn't wait for it past its deadline.
                    return await MergeQueue.answer(within: MergeQueue.Limits.triageTimeout, or: .unread("no answer within 3 minutes")) {
                        MergeQueue.TriageAnswer(await investigate(request) { await MainActor.run { center.isEnabled } })
                    }
                },
                isTriageOn: { [weak self] in self?.ciTriageCenter.isEnabled ?? false }
            ),
            lockFolder: mergeQueueLockFolder,
            gate: { [weak self] parts in
                self.map { $0.passMerges(parts, in: key) } ?? .init(stop: .withheld("Nirux is closing."))
            }
        )
        // One queue per repository in this Nirux; the lock covers the others.
        controller.isRepositoryBusy = { [weak self, weak controller] repository in
            guard let self else { return false }
            return self.mergeQueues.values.contains { $0 !== controller && $0.isRunning && $0.repository == repository }
        }
        controller.onChange = { [weak self] in self?.mergeQueueDidChange(projectID: projectID) }
        controller.onMergeRefused = { [weak self] in self?.giveBackMerges($0, in: key) }
        controller.onMerged = { [weak self] in self?.noteMerged($0, in: key) }
        controller.onQueued = { [weak self] versions in self?.mergeAsks.yeses.lend(versions, to: key) }
        controller.onTaskOutcome = { [weak self, weak controller] ask, outcome in
            guard let self, let controller else { return }
            tellTaskOutcome(outcome, of: ask, in: controller)
        }
        mergeQueues[key] = controller
        return controller
    }

    /// Where a queue looks for its pull requests' worktrees: the project's
    /// workspace folders, and its repository anchors' checkouts, which the
    /// board lists even with no workspace open there (docs/design/spaces.md, S12).
    func mergeQueueFolders(of projectID: String) -> [String] {
        let folders = projectWorkspaces(of: projectID).map(\.cwd)
        let anchors = BoardSections.repositoryAnchors(profiles.first { $0.id == projectID }?.anchors ?? [])
            .compactMap { $0.folder ?? BoardSections.commonDir(of: $0) }
        return folders + anchors.filter { !folders.contains($0) }
    }

    /// The project's queues made so far, by repository name.
    func mergeQueues(of projectID: String) -> [MergeQueueController] {
        mergeQueues.values.filter { $0.projectID == projectID }.sorted { Self.queueOrder($0) < Self.queueOrder($1) }
    }

    private static func queueOrder(_ controller: MergeQueueController) -> String {
        controller.queueRepository.ownerAndName
    }

    /// The agents working or waiting on a dialog in these worktrees (paths
    /// comparable): in any workspace open there, as the board's row counts
    /// them, or in another workspace's shell inside one, as the worktree
    /// clean-up counts foreign agents. "claude working in “api”".
    func mergeQueueBusyAgents(in worktrees: [String], allWorktrees: [String]) -> [String] {
        let snapshot = ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        let isInside = { (folder: String?) -> Bool in
            guard let folder else { return false }
            return MergeQueue.isInside(folder.comparablePath, roots: worktrees, allWorktrees: allWorktrees)
        }
        var busy: [String] = []
        for workspace in workspaces where !workspace.isClosing {
            let isMember = isInside(workspace.cwd)
            for column in workspace.openColumns where isMember || isInside(column.pty?.childCwd) {
                let foreground = column.pty?.foregroundProcess(snapshot: snapshot)
                let agent = projectBoardAgent(of: column, in: workspace, foreground: foreground, snapshot: snapshot, now: now)
                guard let label = MergeQueue.busyLabel(agent.state) else { continue }
                let name = column.pty?.terminalAgent(snapshot: snapshot)?.rawValue ?? "an agent"
                busy.append("\(name) \(label) in “\(workspace.title)”")
            }
        }
        return busy
    }

    /// The space's workspaces (not one closing), each with the branch it
    /// is on and the review passes it recorded: a review counts on the
    /// branch it was recorded on, in whatever workspace it ran.
    static func reviewTasks(of workspaces: [WorkspaceState]) -> [MergeQueue.ReviewTask] {
        workspaces.filter { !$0.isClosing }.map { workspace in
            // Reopened in the background, Nirux hasn't read git for most: with no branch, no review would be missing.
            let branch = if let context = workspace.gitContext { context.branchName } else { checkedOutBranch(in: workspace.focusedWorkingDirectory) }
            return MergeQueue.ReviewTask(branch: branch, runs: workspace.reviewRuns)
        }
    }

    /// From the folder's own files, without git.
    private static func checkedOutBranch(in folder: String) -> String? {
        AgentSessionRecord.checkoutRoot(containing: folder)
            .flatMap { GitRepositoryLayout.resolve(worktreeRoot: $0).gitDirectory }
            .flatMap(headBranch(gitDir:))
    }

    /// Queues running in this Nirux, in sidebar order of their projects.
    var runningMergeQueues: [MergeQueueController] {
        sortedMergeQueues.filter(\.isRunning)
    }

    private var sortedMergeQueues: [MergeQueueController] {
        let order = profiles.map(\.id)
        let rank = { (controller: MergeQueueController) in
            (order.firstIndex(of: controller.projectID) ?? .max, controller.projectID, Self.queueOrder(controller))
        }
        return mergeQueues.values.sorted { rank($0) < rank($1) }
    }

    /// After every step of a queue, and every change to its list. A board
    /// out of sight draws when it shows again.
    func mergeQueueDidChange(projectID: String) {
        for location in projectBoardLocations where location.board.projectID == projectID
            && isProjectBoardShown(location.board) {
            renderProjectBoard(location.board)
        }
        updateMergeQueueStatusBar()
        keepAwake?.update(mergeQueueRunning: !runningMergeQueues.isEmpty)
        settleMergeQueueQuit()
        noticeLeadOfQueues(projectID: projectID)
    }

    /// A queue is the Lead's when it, or a task, started it or added to it, or
    /// the user started what it proposed (`queue_merge` with auto-start off):
    /// what anyone added since doesn't change whose it is.
    private func isLeadsQueue(_ controller: MergeQueueController) -> Bool {
        guard let engine = controller.engine else { return false }
        let proposal = Set(leadQueueProposals[Self.queueProposalKey(controller.key)] ?? [])
        let started = Set(engine.entries.prefix(engine.startCount).map(\.number))
        return engine.startedBy != .user || engine.addedByLead || (!proposal.isEmpty && started.isSubset(of: proposal))
    }

    /// A queue of the space's Lead ended without a person's word, or goes on
    /// without pull requests that left a train: it hears it once, as it
    /// happens, though no user wakes it.
    private func noticeLeadOfQueues(projectID: String) {
        for controller in mergeQueues(of: projectID) {
            guard let engine = controller.engine else { continue }
            let stopped = engine.entries.compactMap { entry in
                if case .stopped(let reason) = entry.step, !entry.isTakenBack { (number: entry.number, reason: reason) } else { nil }
            }
            // Only a train goes on without a pull request it could take again.
            let left = engine.phase.isActive && engine.cadence == .train ? stopped : []
            let heard = mergeQueuesHeard.updateValue((engine.phase, Set(left.map(\.number))), forKey: ObjectIdentifier(controller))
            let repository = controller.queueRepository.ownerAndName
            let current = engine.current.flatMap { engine.entries[safe: $0]?.number }
            let text = engine.phase.isActive
                ? MergeQueue.leadLeftNotice(repository: repository, left: left.filter { heard?.left.contains($0.number) != true })
                : MergeQueue.leadEndNotice(
                    repository: repository, phase: engine.phase, isLeads: true,
                    merged: engine.entries.filter { $0.step == .done }.map(\.number),
                    left: stopped.map(\.number).filter { $0 != current }, waiting: engine.notRidden,
                    listIsLeads: controller.nextList.isLeads, current: current,
                    resumable: controller.saved?.resumableTrain
                )
            guard heard?.phase.isActive == true, isLeadsQueue(controller), let text, let lead = leadMissionParent(inSpace: projectID) else {
                continue
            }
            tellProposer(lead, text)
        }
    }

    // MARK: The board

    /// What the board shows of a section's queue; nil while it can't show
    /// one (no repository, a deleted project, board.json unread). Only
    /// reads: `refreshMergeQueuesElsewhere` reads the saved file again.
    func projectBoardQueueState(_ board: ProjectBoardController, section: BoardSections.Section) -> ProjectBoard.QueueState? {
        guard let repository = board.repository(of: section)?.gitHub, board.loaded != nil,
              profiles.contains(where: { $0.id == board.projectID })
        else { return nil }
        // Made once per repository: it reads the saved queue.
        let controller = mergeQueue(projectID: board.projectID, repository: repository)
        controller.refreshJournalAvailabilityIfStale()
        var state = queueState(of: controller)
        state.startProblems = board.loaded(for: section)?.queueStartProblems ?? ["board.json isn’t read yet."]
        return state
    }

    /// The project's queues running here or in another Nirux on a
    /// repository none of the board's sections has (board.json changed
    /// since it started): their Stop stays in reach.
    func projectBoardOrphanQueues(_ board: ProjectBoardController) -> [MergeQueueController] {
        let shown = Set(board.sections.compactMap { board.repository(of: $0)?.gitHub })
        return mergeQueues(of: board.projectID).filter { controller in
            (controller.isRunning || controller.runsElsewhere) && !shown.contains(controller.queueRepository)
        }
    }

    /// An orphan queue's state, on a line named after its repository: its
    /// numbers match none of the board's rows.
    func orphanQueueState(_ controller: MergeQueueController) -> ProjectBoard.QueueState {
        var state = queueState(of: controller)
        let name = controller.queueRepository.ownerAndName
        state.entries = []
        state.selection = []
        state.startProblems = ["\(name) isn’t one of this board’s repositories now."]
        return state
    }

    /// The queue shown: running here, running elsewhere, or the last one.
    private func queueState(of controller: MergeQueueController) -> ProjectBoard.QueueState {
        var state = ProjectBoard.QueueState(isDryRun: controller.isDryRun, dryRunReason: controller.dryRunReason)
        state.hasJournalFile = controller.hasJournalFile
        state.selection = controller.selection(for: controller.queueRepository)
        state.takesAdditions = controller.takesAdditions
        state.additions = controller.additions
        state.trainNumber = controller.isRunning ? controller.engine?.train?.number : nil
        state.resumes = controller.resumableTrain?.number
        state.isConfirming = mergeQueueConfirmation != nil
        state.selectionBusyReason = mergeQueueSelectionBusy
        let shown: (entries: [MergeQueue.Entry], workflow: String?)?
        if let engine = controller.engine, controller.isRunning {
            state.run = .running(isStopping: engine.phase == .stopping)
            state.status = engine.statusText
            shown = (engine.entries, engine.settings.postMergeWorkflow)
        } else if controller.runsElsewhere, let saved = controller.saved {
            state.run = .elsewhere
            state.status = saved.statusText
            shown = (saved.entries, saved.postMergeWorkflow)
        } else if let engine = controller.engine {
            state.run = .ended
            state.status = controller.stopReason.map { "Stopped: \($0.message)" } ?? engine.statusText
            state.statusIsFailure = controller.stopReason?.isProblem == true
            shown = (controller.saved?.entries ?? engine.entries, engine.settings.postMergeWorkflow)
        } else if let saved = controller.saved {
            state.run = .ended
            state.status = saved.statusText
            state.statusIsFailure = saved.status == .stopped && saved.stopReason?.isProblem != false
            shown = (saved.entries, saved.postMergeWorkflow)
        } else {
            shown = nil
        }
        if state.run == .ended { state.stoppedAt = controller.saved?.savedAt }
        if let shown {
            state.workflow = shown.workflow
            state.entries = shown.entries
        }
        return state
    }

    /// The queue a board's line shows: a section's (nil: the board's only
    /// one), or one left running on a repository the board no longer has.
    func boardQueue(_ board: ProjectBoardController, section id: String?) -> MergeQueueController? {
        if let id, let orphan = projectBoardOrphanQueues(board).first(where: { Self.orphanSectionID($0) == id }) {
            return orphan
        }
        return board.section(id: id).flatMap { section in
            board.repository(of: section).map { mergeQueue(projectID: board.projectID, repository: $0.gitHub) }
        }
    }

    /// The id of an orphan queue's section on a board with several lines.
    static func orphanSectionID(_ controller: MergeQueueController) -> String {
        "queue:" + controller.queueRepository.ownerAndName
    }

    /// At each status refresh: a queue another Nirux runs is looked at
    /// again now and then (`reloadSavedIfStale`), outside any render.
    func refreshMergeQueuesElsewhere() {
        for controller in mergeQueues.values where controller.runsElsewhere {
            controller.reloadSavedIfStale()
        }
    }

    func addToMergeQueue(_ number: Int, board: ProjectBoardController, section id: String?) {
        if let busy = mergeQueueSelectionBusy { return showToast(busy) }
        guard board.loaded != nil else { return showToast("The board is still loading") }
        guard let section = board.section(id: id), let repository = board.repository(of: section)?.gitHub else {
            return showToast("The board has no GitHub repository: open Board Settings…")
        }
        mergeQueue(projectID: board.projectID, repository: repository).addToSelection(number, repository: repository)
    }

    func removeFromMergeQueue(_ number: Int, board: ProjectBoardController, section id: String?) {
        if let busy = mergeQueueSelectionBusy { return showToast(busy) }
        guard let section = board.section(id: id), let repository = board.repository(of: section)?.gitHub else { return }
        let queue = mergeQueue(projectID: board.projectID, repository: repository)
        noteTakenOffList(Set(queue.removable).intersection([number]), in: queue)
        queue.removeFromSelection(number)
    }

    /// Why the queue's list can't change now, if it can't; as the Board's
    /// Merge stations say it.
    var mergeQueueSelectionBusy: String? {
        if mergeQueueQuit != nil { return "Nirux is stopping the merge queue to quit" }
        if mergeQueueConfirmation != nil { return "The confirmation sheet is open: change the list once it closes" }
        return nil
    }

    /// Stop, from a board's queue line: before the next command.
    func stopMergeQueue(board: ProjectBoardController, section id: String?) {
        boardQueue(board, section: id).map(stopForUser)
    }

    private func stopForUser(_ queue: MergeQueueController) {
        noteClick(.no, on: queue)
        takeBackMergeYeses(of: queue.key)
        queue.stop()
    }

    /// What the user's click says of what this running queue hasn't merged yet.
    private func noteClick(_ word: Agreement.Word, on queue: MergeQueueController) {
        guard queue.isRunning, !queue.isDryRun, let engine = queue.engine else { return }
        let left = engine.entries.filter { $0.mergeCommit == nil && !$0.isTakenBack }
        Self.noteQueueClick(word, left.map { ($0.number, $0.heads.last) }, in: queue.queueRepository, spaceID: queue.projectID)
    }

    /// Deleting a space whose queue runs would take its folders, and its
    /// board's Stop, away: stop the queue first.
    func refuseToDeleteSpaceWithRunningQueue(profileID: String) -> Bool {
        guard mergeQueues(of: profileID).contains(where: \.isRunning) else { return false }
        let alert = NSAlert()
        alert.messageText = "This space’s merge queue is running"
        alert.informativeText = "Stop it from the board or the status bar, then delete the space."
        runModal(alert)
        return true
    }

    /// The Board's Start. A train that waited for its checks when a pause
    /// or a quit stopped its queue goes on as it was confirmed; anything
    /// else, other Board Settings included, opens the confirmation sheet.
    func startOrResumeMergeQueue(board: ProjectBoardController, section id: String?) {
        guard mergeQueueConfirmation == nil, mergeQueueQuit == nil, let section = board.section(id: id),
              let settings = board.loaded(for: section)?.queueSettings,
              case let controller = mergeQueue(projectID: board.projectID, repository: settings.gitHubRepository),
              case _ = leaveOutRefused(controller), controller.resumableTrain != nil
        else { return requestMergeQueueStart(board: board, section: id) }
        guard let refusal = controller.resume(settings: settings, pass: .yes) else {
            noteClick(.yes, on: controller)
            agreeToResumed(controller)
            dismissedMergeQueueNotices.remove(controller.key)
            return mergeQueueDidChange(projectID: board.projectID)
        }
        showToast(refusal.message)
        requestMergeQueueStart(board: board, section: id)
    }

    // MARK: Start: the confirmation sheet

    /// Start: the sheet reads the queued pull requests on GitHub as they
    /// are now, then shows what will happen. Every Start opens a new one.
    /// `author`: who opens it, the user or a Lead's `queue_merge`.
    /// `leadAsks`: what the Lead asked for on a card, or to add to a running
    /// train. Those its queue has already (they wait for a later train, or
    /// left one) are confirmed again.
    func requestMergeQueueStart(
        board: ProjectBoardController, section id: String?, cadence given: MergeQueue.Cadence? = nil,
        by author: MergeQueue.NextList.Author = .user, leadAsks: [Int] = []
    ) {
        // Already open: in front, which says it.
        if let open = mergeQueueConfirmation { return open.focus() }
        guard mergeQueueQuit == nil else { return showToast("Nirux is stopping the merge queue to quit") }
        guard let section = board.section(id: id), let loaded = board.loaded(for: section) else {
            return showToast("The board is still loading")
        }
        guard let settings = loaded.queueSettings else {
            let problem = loaded.queueStartProblems.first ?? "The board isn’t configured yet: open Board Settings…"
            return showToast(problem.hasSuffix(".") ? String(problem.dropLast()) : problem)
        }
        let controller = mergeQueue(projectID: board.projectID, repository: settings.gitHubRepository)
        // A train that runs takes what the list holds more than its queue, for the train after it.
        let joins = controller.takesAdditions
        guard joins || !controller.isRunning else { return showToast("The merge queue is already running") }
        guard !controller.runsElsewhere else {
            return showToast("Another Nirux runs this repository’s queue: wait until it ends")
        }
        let numbers = joins ? controller.additions + leadAsks.filter { !controller.additions.contains($0) }
            : leadAsks.isEmpty ? controller.selection(for: settings.gitHubRepository) : leadAsks
        guard !numbers.isEmpty else { return showToast("Add pull requests to the queue first") }
        // What tasks propose, they propose for a train.
        let isForTrain = controller.taskAsks.contains { numbers.contains($0.number) }
            && MergeQueue.Confirmation.unavailability(of: .train, settings: settings) == nil
        let cadence = joins ? .train : given ?? (isForTrain ? .train : .standard)
        if author == .user { controller.claimSelectionForUser() }
        let panel = MergeQueueConfirmationPanel(
            projectID: board.projectID, repository: settings.gitHubRepository, isDryRun: controller.isDryRun,
            numbers: numbers, dryRunReason: controller.dryRunReason, joinsRunningTrain: joins,
            isAskedByLead: !leadAsks.isEmpty
        )
        panel.onStart = { [weak self, weak panel] confirmation in
            guard let self, let panel else { return }
            self.confirmMergeQueueStart(confirmation, panel: panel)
        }
        mergeQueueConfirmation = panel
        panel.show(attachedTo: window, repository: settings.repository, baseBranch: settings.baseBranch)
        renderMergeQueueBoards()
        let reading = controller.readConfirmation(
            settings: settings, numbers: numbers, cadence: cadence
        ) { [weak panel, weak controller] reading in
            guard let panel, panel.isShown else { return }
            // Merged or closed: they can never join, and may have no row
            // left to remove them from.
            let closed = reading.candidates.filter { $0.pullRequest.map { !$0.isOpen } == true }
            controller?.pruneSelection(closed: Set(closed.map(\.number)))
            var confirmation = MergeQueue.confirmation(reading)
            if joins { confirmation.joinRunningTrain() } else { confirmation.select(cadence) }
            panel.update(confirmation)
            if let reason = confirmation.refusal(for: cadence) { panel.showError(reason) }
        }
        panel.onDismiss = { [weak self, weak panel] in
            // A sheet closed while it reads: the reads still to come don't run.
            reading.cancel()
            guard let self, let panel, self.mergeQueueConfirmation === panel else { return }
            self.mergeQueueConfirmation = nil
            self.renderMergeQueueBoards()
        }
    }

    /// The sheet's Start: with the settings it showed, which board.json
    /// must still hold for its repository, and its list in its order.
    func confirmMergeQueueStart(_ confirmation: MergeQueue.Confirmation, panel: MergeQueueConfirmationPanel) {
        guard confirmation.canStart else { return }
        guard mergeQueueQuit == nil else { return panel.showError("Nirux is quitting.") }
        guard profiles.contains(where: { $0.id == panel.projectID }) else {
            return panel.showError("This space was deleted.")
        }
        guard hasTeam(inSpace: panel.projectID) else {
            return panel.showError("This space’s Lead and team are off: turn them on in Space Settings › Lead.")
        }
        let loaded = BoardConfigStore(spaceID: panel.projectID)?.load()
        let holdsSettings = loaded.map { loaded in
            loaded.entries.contains { loaded.view(for: $0.slot).queueSettings == confirmation.settings }
        } ?? false
        guard holdsSettings, confirmation.settings.gitHubRepository == panel.repository else {
            return panel.showError("Board Settings changed since this sheet read GitHub: Cancel, then Start again.")
        }
        let controller = mergeQueue(projectID: panel.projectID, repository: panel.repository)
        guard controller.isDryRun == confirmation.isDryRun else { return panel.showError("Cancel, then Start again.") }
        let numbers = Set(confirmation.entries.map(\.number)), left = leftToCard(by: numbers, in: controller.key)
        let isLeads = panel.isAskedByLead || isAskedByLead(numbers, in: controller.key)
        if let refusal = startConfirmed(confirmation, askedByLead: isLeads, leaving: left, in: controller) {
            return panel.showError(refusal.message)
        }
        if !controller.isDryRun {
            Self.noteQueueClick(.yes, confirmation.entries.map { ($0.number, $0.head) }, in: panel.repository, spaceID: panel.projectID)
        }
        settleMergeAsk(startedInSheet: confirmation, in: controller.key)
        panel.dismiss()
    }

    /// Starts what the user confirmed, in the sheet or on a card, or adds it
    /// to the train that runs. `others`: what tasks proposed and it says
    /// nothing of. Returns why not, if it can't.
    func startConfirmed(
        _ confirmation: MergeQueue.Confirmation, askedByLead: Bool, leaving others: Set<Int> = [], in controller: MergeQueueController
    ) -> MergeQueueController.StartRefusal? {
        // The Lead hears of its queue's end; a list the user prepared stays theirs.
        if askedByLead, !confirmation.joinsRunningTrain {
            let numbers = confirmation.entries.map(\.number)
            if controller.nextList.isLeads { controller.proposeSelection(numbers, repository: controller.queueRepository) }
            leadQueueProposals[Self.queueProposalKey(controller.key)] = numbers
        }
        if let refusal = confirmation.joinsRunningTrain ? controller.add(confirmation, askedBy: askedByLead ? .lead : .user, pass: .yes)
            : controller.start(confirmation, leaving: others, pass: .yes) { return refusal }
        if confirmation.joinsRunningTrain { forecastNextTrain(controller) }
        dismissedMergeQueueNotices.remove(controller.key)
        mergeQueueDidChange(projectID: controller.projectID)
        return nil
    }

    /// git's trial of what a running train's queue was just given: the
    /// Lead whose queue it is, or the user, hears early of a pull request
    /// that won't merge on that train.
    func forecastNextTrain(_ controller: MergeQueueController) {
        let projectID = controller.projectID
        let repository = controller.queueRepository.ownerAndName
        controller.forecast { [weak self, weak controller] forecast in
            guard let self, let controller, let forecast else { return }
            if self.isLeadsQueue(controller), let lead = self.leadMissionParent(inSpace: projectID),
               let notice = MergeQueue.leadForecastNotice(repository: repository, left: forecast.left) {
                self.tellProposer(lead, notice)
            } else {
                self.showToast(forecast.text)
            }
        }
    }

    /// The boards on screen; the others draw when they show again.
    private func renderMergeQueueBoards() {
        for location in projectBoardLocations where isProjectBoardShown(location.board) {
            renderProjectBoard(location.board)
        }
    }

    // MARK: The status bar

    /// A running queue, with Stop; else one that ended this launch, until
    /// dismissed. A click shows its board.
    func updateMergeQueueStatusBar() {
        let queues = sortedMergeQueues
        let running = queues.filter(\.isRunning)
        // The last to end, so a newer stop never hides behind an older notice. None whose click would find no Board.
        let ended = queues.filter {
            !$0.isRunning && $0.engine != nil && !dismissedMergeQueueNotices.contains($0.key) && hasTeam(inSpace: $0.projectID)
        }
            .max { ($0.saved?.savedAt ?? .distantPast) < ($1.saved?.savedAt ?? .distantPast) }
        guard let shown = running.first ?? ended, let engine = shown.engine else {
            return statusBar.showQueue(nil)
        }
        let projectID = shown.projectID
        let key = shown.key
        let prefix = shown.isDryRun ? "Queue (dry run)" : "Queue"
        var text: String
        var isFailure = false
        switch engine.phase {
        case .idle, .running, .paused, .stopping:
            text = "\(prefix): \(engine.statusText)"
        case .stopped(let reason):
            text = "\(prefix) stopped: \((shown.stopReason ?? reason).message)"
            isFailure = reason.isProblem
        case .finished:
            text = "\(prefix) finished: \(engine.entries.filter { $0.step == .done }.count) merged"
        }
        if running.count > 1 { text += " (+\(running.count - 1) other queue\(running.count == 2 ? "" : "s"))" }
        // Stop reaches every running queue, not only the one shown.
        let stopsAll = running.count > 1
        let project = profiles.first { $0.id == projectID }?.name ?? BoardColumnView.deletedSpace
        var notice = StatusBarView.QueueNotice(
            text: text,
            isRunning: shown.isRunning,
            // Stop All stays in reach while any queue isn't stopping yet.
            isStopping: stopsAll ? running.allSatisfy { $0.engine?.phase == .stopping } : engine.phase == .stopping,
            isDryRun: shown.isDryRun,
            isFailure: isFailure,
            stopsAll: stopsAll
        )
        notice.tooltip = "\(project) · \(engine.settings.repository) into \(engine.settings.baseBranch)\n\(text)\n"
            + "Click to show the space’s board."
            + (shown.isDryRun ? "\n" + MergeQueue.dryRunTooltip(reason: shown.dryRunReason) : "")
        statusBar.onQueueClick = { [weak self] in self?.showProjectBoard(projectID: projectID) }
        statusBar.onQueueStop = { [weak self] in
            guard let self else { return }
            if stopsAll {
                self.runningMergeQueues.forEach(self.stopForUser)
            } else {
                self.mergeQueues[key].map(self.stopForUser)
            }
        }
        statusBar.onQueueDismiss = { [weak self] in
            guard let self else { return }
            self.dismissedMergeQueueNotices.insert(key)
            self.updateMergeQueueStatusBar()
        }
        statusBar.showQueue(notice)
    }

    /// Brings the project's board to the front, opening one in its first
    /// workspace if it has none.
    func showProjectBoard(projectID: String) {
        if let location = projectBoardLocation(projectID: projectID) {
            return focusProjectBoard(location)
        }
        guard hasTeam(inSpace: projectID) else { return showToast(noBoardWithoutTeam(spaceID: projectID)) }
        guard let workspace = projectWorkspaces(of: projectID).first(where: { !$0.isInactive })
            ?? projectWorkspaces(of: projectID).first
        else { return showToast("This space has no workspace to open its board in") }
        focusWorkspace(id: workspace.id)
        guard activeWorkspace === workspace else { return showToast("Couldn’t open the board", tone: .error) }
        openProjectBoard()
    }

    // MARK: Quitting

    /// A quit while a queue runs: the question, then the wait for the
    /// queues to stop. Main thread only.
    @MainActor
    final class MergeQueueQuit {
        let reply: @MainActor (Bool) -> Void
        /// The user chose to stop the queues and quit.
        var isConfirmed = false
        var isAnswered = false

        init(reply: @escaping @MainActor (Bool) -> Void) {
            self.reply = reply
        }
    }

    /// A call already sent answers within the client's timeout (2 min);
    /// the quit doesn't wait longer than this (2.5 min).
    static let mergeQueueQuitTimeout: TimeInterval = GitHubCLIQueueClient.mutationTimeout + 30

    /// `applicationShouldTerminate`: while a queue runs, ask first
    /// (section 3.6), without a modal loop in the caller. On "Stop Queue
    /// and Quit", every queue stops before its next command; a call
    /// already sent is waited for, so the journal records its answer.
    /// `reply` gets the decision when this returns `.terminateLater`, never
    /// before it returns.
    func mergeQueueTerminateReply(reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        // The question is on screen, or a quit already waits for its queues.
        guard mergeQueueQuit == nil else { return .terminateCancel }
        guard !runningMergeQueues.isEmpty else { return .terminateNow }
        let quit = MergeQueueQuit(reply: reply)
        mergeQueueQuit = quit
        // After this returns: an answer that comes at once must not reach
        // AppKit before `.terminateLater` does. Through the run loop, which
        // AppKit's wait runs, not the main queue: a quit asked from a
        // main-queue block would never see a block of it (`requestQuit`).
        // The queues' own main-queue answers keep coming meanwhile.
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
            // On the main thread, which Swift 6.1 doesn't infer for this block.
            MainActor.assumeIsolated { self?.askToQuitWithMergeQueues(quit) }
        }
        return .terminateLater
    }

    /// The main window's close button quits Nirux. While a queue runs, the
    /// window stays, and the quit asks the one question of
    /// `mergeQueueTerminateReply`.
    func mainWindowShouldClose() -> Bool {
        // Changes typed in Space Settings or an editor ask first too: a
        // Cancel must leave the window there.
        spaceSettings?.panel?.makeFirstResponder(nil)
        guard !runningMergeQueues.isEmpty || spaceSettings?.hasUnsavedChanges == true || hasUnsavedEditors else { return true }
        // From the next turn of the run loop, after the close returns.
        sideEffects.requestQuit()
        return false
    }

    private func askToQuitWithMergeQueues(_ quit: MergeQueueQuit) {
        guard mergeQueueQuit === quit else { return }
        let running = runningMergeQueues
        guard !running.isEmpty else {
            // Ended meanwhile: nothing to ask.
            mergeQueueQuit = nil
            return answerMergeQueueQuit(quit, true)
        }
        let isDryRun = running.allSatisfy(\.isDryRun)
        let kind = isDryRun ? "dry-run merge queue" : "merge queue"
        let one = running.count == 1
        let message = one ? "A \(kind) is running" : "\(running.count) \(kind)s are running"
        var details = running.compactMap { controller -> String? in
            guard let engine = controller.engine else { return nil }
            return "\(engine.settings.repository): \(engine.statusText)"
        }
        details.append("")
        details.append(isDryRun
            ? "Quitting stops \(one ? "it" : "them") before the next command. A dry run sends nothing to GitHub: "
                + "nothing is left half done."
            : "Quitting stops \(one ? "the queue before its" : "the queues before their") next command. A merge or a "
                + "branch update already sent to GitHub finishes first: Nirux waits for its answer, "
                + "\(Int(Self.mergeQueueQuitTimeout)) seconds at most. Nothing resumes by itself at the "
                + "next launch: the board shows where \(one ? "it" : "each") stopped, and offers to resume a train that waited for its checks. "
                + "A Lead allowed to start queues can queue its own pull requests again: press Stop before you quit to prevent that.")
        let confirm = one ? "Stop Queue and Quit" : "Stop Queues and Quit"
        // Quit from the Dock while Nirux is hidden: the question must show.
        sideEffects.comeToFront()
        sideEffects.confirmQuitWithMergeQueue(message, details.joined(separator: "\n"), confirm, window) { [weak self] confirmed in
            guard let self, self.mergeQueueQuit === quit else { return }
            guard confirmed else {
                self.mergeQueueQuit = nil
                return self.answerMergeQueueQuit(quit, false)
            }
            quit.isConfirmed = true
            // No new queue starts from here on.
            self.mergeQueueConfirmation?.dismiss()
            // A queue that stops at once answers through `settleMergeQueueQuit`.
            for controller in self.runningMergeQueues { controller.stop(quitting: true) }
            guard !self.runningMergeQueues.isEmpty else { return self.answerMergeQueueQuit(quit, true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.mergeQueueQuitTimeout) { [weak self] in
                guard let self, self.mergeQueueQuit === quit, !quit.isAnswered else { return }
                NiruxDebugLog.log("MergeQueue: quitting while a call already sent hasn’t answered")
                self.runningMergeQueues.forEach { $0.stop() }
                self.answerMergeQueueQuit(quit, true)
            }
        }
    }

    /// A queue changed: a confirmed quit goes on once none runs. (No queue
    /// starts once the quit is asked: Start refuses.)
    func settleMergeQueueQuit() {
        guard let quit = mergeQueueQuit, quit.isConfirmed, !quit.isAnswered, runningMergeQueues.isEmpty else { return }
        answerMergeQueueQuit(quit, true)
    }

    private func answerMergeQueueQuit(_ quit: MergeQueueQuit, _ confirmed: Bool) {
        guard !quit.isAnswered else { return }
        quit.isAnswered = true
        quit.reply(confirmed)
    }
}

extension MergeQueueController {
    var key: MergeQueueKey { MergeQueueKey(projectID: projectID, repository: queueRepository) }
}
