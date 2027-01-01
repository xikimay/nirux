import AppKit

// MARK: - Queueing without a sheet (queue_merge, queue_pull_request)

extension NiruxShellView {
    static let queuePreflightUnderWay = "Nirux is already reading pull requests for this repository’s merge queue: call again in a moment."

    /// Reads `numbers` as a Start's sheet does, once at a time for each
    /// queue: false while another read runs. `completion` also gets why the
    /// answer no longer stands.
    func readQueuePreflight(
        _ controller: MergeQueueController, board: ProjectBoardController, section: BoardSections.Section,
        settings: BoardConfig.QueueSettings, numbers: [Int], cadence: MergeQueue.Cadence,
        then completion: @escaping @MainActor @Sendable (_ reading: MergeQueue.ConfirmationReading, _ problem: String?) -> Void
    ) -> Bool {
        let key = controller.key
        guard pendingQueuePreflights.insert(key).inserted else { return false }
        let driver = controller.driver
        let folders = Set(controller.local.folders())
        controller.readConfirmation(settings: settings, numbers: numbers, cadence: cadence) { [self] reading in
            defer {
                pendingQueuePreflights.remove(key)
                mergeAsks.afterRead.removeValue(forKey: key)?.forEach { $0() }
            }
            let isSameBoard = projectBoardLocation(projectID: key.projectID)?.board === board
                && board.section(id: section.id)?.slot == section.slot
                && BoardConfigStore(spaceID: key.projectID)?.load().view(for: section.slot).queueSettings == settings
            let problem: String? = if !isSameBoard {
                "The Board or its queue settings changed during preflight. Review the queue on the Board."
            } else if Set(controller.local.folders()) != folders {
                "The space’s worktrees changed during preflight. Review the queue on the Board."
            } else if mergeQueueQuit != nil || mergeQueueConfirmation != nil || controller.driver !== driver {
                "The queue changed during preflight. Review it on the Board."
            } else {
                nil
            }
            completion(reading, problem)
        }
        return true
    }
}

// MARK: - A task queues its own pull request (docs/design/project-board.md, section 3.12)

/// The tool checks the pull request and keeps the ask (`MergeQueue.TaskAsk`);
/// `runTaskQueues` alone starts a train or adds to one, with all that was
/// asked.
extension NiruxShellView {
    /// Why asks that could leave by themselves still wait.
    struct TaskQueueHold: Equatable {
        /// GitHub is read again, and the Lead hears of a hold that lasts, after this long.
        static let retry: TimeInterval = 5 * 60

        let reason: String
        let since: TimeInterval
        /// Nil: nothing was read, it ends with its cause.
        let readAgainAt: TimeInterval?
        let isTold: Bool
    }

    // MARK: queue_pull_request

    func taskQueuePullRequest(from caller: WorkspaceState, agentUUID: String, answer: @escaping LeadAnswer) {
        guard isTaskQueueing(caller.id) else {
            return answer("Only the agent of an open task on this Mac queues its pull request: the user does it on the Board.", true)
        }
        guard let board = projectBoardLocation(projectID: caller.profileID)?.board else {
            return answer("The space’s Board isn’t open, and the merge queue runs from it: ask the user to open it (⌃⌘B), then try again.", true)
        }
        guard board.loaded != nil else { return answer("The Board is still loading: try again in a moment.", true) }
        // Git, then GitHub, read now: the agent may just have pushed the branch and opened its pull request.
        GitDetect.contextAsync(at: caller.cwd, startFolder: caller.cwd) { [self] checkout in
            guard case .observed(let context) = checkout, let branch = context.branchName else {
                return answer("Your folder isn’t on a branch: check out your pull request’s, then call again.", true)
            }
            guard let repository = context.upstreamRepository else {
                return answer("Your branch \(branch) pushes to no GitHub repository yet: push it with git push -u, open its pull request, "
                    + "then call again.", true)
            }
            findTaskPullRequest(of: branch, in: repository, board: board, answer: answer) { pullRequest, section, settings in
                let ask = MergeQueue.TaskAsk(number: pullRequest.number, workspaceID: caller.id, agentUUID: agentUUID,
                                             askedAt: Date().timeIntervalSince1970, stage: .proposed, head: pullRequest.headOid)
                self.checkTaskAsk(ask, board: board, section: section, settings: settings, answer: answer)
            }
        }
    }

    private func findTaskPullRequest(
        of branch: String, in repository: GitHubRepository, board: ProjectBoardController, answer: @escaping LeadAnswer,
        then found: @escaping (ProjectBoard.PullRequest, BoardSections.Section, BoardConfig.QueueSettings) -> Void
    ) {
        guard let section = board.sections.first(where: { board.repository(of: $0)?.gitHub == repository }) else {
            return answer("Nirux has no queue for \(repository.ownerAndName), which isn’t one of the Board’s repositories: tell the user, and "
                + "merge it with gh only if they asked for the merge.", true)
        }
        guard let settings = board.loaded(for: section)?.queueSettings, settings.gitHubRepository == repository else {
            let problem = board.loaded(for: section)?.queueStartProblemForAgent ?? "Board Settings aren’t set up for it yet. Tell the user."
            return answer("\(repository.ownerAndName)’s merge queue can’t start: \(problem)", true)
        }
        board.readOpenPullRequests(section: section.id) {
            let reads = board.reads[section.id]
            if let failure = reads?.errors[.openPullRequests] {
                return answer("Nirux couldn’t read the open pull requests of \(repository.ownerAndName) (\(failure.message)): nothing was queued, "
                    + "try again.", true)
            }
            let own = reads?.openPullRequests?.filter { $0.isFromConfiguredRepository && $0.headRefName == branch } ?? []
            guard let pullRequest = own.first(where: { $0.baseRefName == settings.baseBranch }) ?? own.first else {
                return answer("Nirux finds no open pull request of \(branch) in \(repository.ownerAndName): open it, then call again.", true)
            }
            found(pullRequest, section, settings)
        }
    }

    private func checkTaskAsk(
        _ ask: MergeQueue.TaskAsk, board: ProjectBoardController, section: BoardSections.Section, settings: BoardConfig.QueueSettings,
        answer: @escaping LeadAnswer
    ) {
        let controller = mergeQueue(projectID: board.projectID, repository: settings.gitHubRepository)
        let pullRequest = "#\(ask.number)"
        if let underWay = mergesUnderWay([(ask.number, ask.head)], in: controller) {
            let isQueued = controller.isRunning && controller.engine?.keeps(ask.number, at: ask.head) == true
            keep(ask, isQueued ? .queued : whyOnlyProposed(controller, settings: settings) == nil ? .due : .proposed, in: controller)
            return answer("\(underWay) A line comes when \(pullRequest) is merged, leaves its train or the queue stops: don’t wait for it.", false)
        }
        // Whatever changed meanwhile, the pass that queues it reads it all again.
        let isRead = readQueuePreflight(controller, board: board, section: section, settings: settings, numbers: [ask.number],
                                        cadence: .train) { [self] reading, _ in
            let isUnsettled = reading.candidates.first?.isUnsettled(settings: settings) != false
            var ask = ask
            ask.head = reading.candidates.first.flatMap(Self.head) ?? ask.head
            guard isTaskQueueing(ask.workspaceID) else { return answer("This task was closed: nothing was queued.", true) }
            if controller.isRunning, controller.engine?.keeps(ask.number, at: reading.candidates.first?.pullRequest?.headOid) == true {
                keep(ask, .queued, in: controller)
                return answer("\(pullRequest) is already in the running merge queue. " + taskQueueEnding(ask, in: controller), false)
            }
            let isRefused = isMergeRefused(ask.number, in: controller.key)
            let proposal = whyOnlyProposed(controller, settings: settings) ?? (isRefused ? "the user said no to an earlier version of it"
                : isKeptBack(ask.number, in: controller.key) ? "the user unticked it on their card" : nil)
            if proposal != nil, asksUser(about: ask.number, in: controller.key), let head = ask.head,
               let refusedAt = refusedAt(MergeVersion(number: ask.number, head: head), in: controller.key) {
                return answer("The user said no to merging \(pullRequest) at \(MergeQueue.Engine.short(head)) (\(Self.day(refusedAt))): nothing was "
                    + "proposed. Call again once you pushed a change; for this version, only if they bring it up: ask them “Merge \(pullRequest)?”, "
                    + "and call again after their yes.", true)
            }
            let refusal = refusal(of: reading, in: controller, byItself: proposal == nil)
            guard !reading.candidates.isEmpty else {
                return answer("\(refusal?.reason ?? "GitHub didn’t answer.") Nothing was queued: try again in a few minutes.", true)
            }
            // What a sheet only warns of is the user's to judge there.
            let blocking = proposal == nil ? refusal.flatMap { $0.number == nil ? nil : $0.reason }
                : MergeQueue.confirmation(reading).excluded.first.map { "#\($0.number): \($0.reason)" }
            if let blocking, !isUnsettled {
                return answer("\(blocking) Nothing was queued: fix it, push, then call again. If only the user can settle it, tell them: "
                    + "they can still queue \(pullRequest) on the Board.", true)
            }
            if proposal == nil, let gap = reviewGap(of: reading.candidates.first, in: controller) {
                return answer("\(pullRequest): \(gap) Nothing was queued: once nothing is left to fix, call again with nothing pushed since that "
                    + "review. If only the user can settle it, tell them: they can still queue \(pullRequest) on the Board.", true)
            }
            if let proposal {
                proposeTaskAsk(ask, refusal, why: proposal, in: controller, answer: answer)
            } else {
                keep(ask, .due, in: controller)
                answerDue(ask, refusal, in: controller, answer: answer)
            }
        }
        if !isRead { answer(Self.queuePreflightUnderWay, true) }
    }

    private func taskQueueEnding(_ ask: MergeQueue.TaskAsk, in controller: MergeQueueController) -> String {
        let kept = controller.taskAsks.first { $0.number == ask.number && $0.agentUUID != ask.agentUUID }
        let line = kept.map { first in
            (workspace(of: first)?.squad?.member(first.agentUUID)?.name ?? "Another agent of this task") + " asked first, and gets a line"
        } ?? "A line comes"
        return "End your turn now: the queue takes it only while every agent in this folder sits at its prompt. \(line) when it is merged, "
            + "leaves its train or the queue stops: don’t wait for it."
    }

    /// One agent hears of it, so that two don't put it right at once: the
    /// first of its task that asked, while it runs.
    private func keep(_ asked: MergeQueue.TaskAsk, _ stage: MergeQueue.TaskAsk.Stage, in controller: MergeQueueController) {
        var ask = asked
        ask.stage = stage
        if let first = controller.taskAsks.first(where: { $0.number == ask.number && $0.workspaceID == ask.workspaceID }),
           isRunning(first.agentUUID, in: workspace(of: first)) {
            ask.agentUUID = first.agentUUID
        }
        controller.ask(ask)
        if mergeQueueSelectionBusy == nil { listTaskAsks(controller) }
    }

    private func workspace(of ask: MergeQueue.TaskAsk) -> WorkspaceState? { workspaces.first { $0.id == ask.workspaceID } }

    private func isRunning(_ agentUUID: String, in task: WorkspaceState?) -> Bool {
        task?.columns.first { $0.agentUUID == agentUUID }?.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.interactiveAgent != nil
    }

    /// Beside what the Lead proposed, whose queue it stays once the user starts both.
    private func listTaskAsks(_ controller: MergeQueueController) {
        controller.listTaskAsks()
        let proposalKey = Self.queueProposalKey(controller.key)
        leadQueueProposals[proposalKey] = leadQueueProposals[proposalKey].map { Array(Set($0).union(controller.taskAsks.map(\.number))) }
    }

    private func answerDue(
        _ ask: MergeQueue.TaskAsk, _ refusal: MergeQueue.ConfirmationReading.Refusal?, in controller: MergeQueueController, answer: LeadAnswer
    ) {
        let when = if controller.takesAdditions {
            "rides the train after the one running."
        } else if let reason = taskTrainHold(controller) {
            "waits. " + reason
        } else {
            "leaves in the next train, about " + departure(controller).formatted(date: .omitted, time: .shortened)
                + ", with what other tasks queue by then."
        }
        let hold = refusal.map { " It can’t yet: \($0.reason) Nirux tries again by itself." } ?? ""
        answer("#\(ask.number) \(when)\(hold) " + taskQueueEnding(ask, in: controller), false)
    }

    private func departure(_ controller: MergeQueueController) -> Date {
        let due = controller.taskAsks.filter { $0.stage == .due }
        return MergeQueue.TaskAsk.departure(of: due).map(Date.init(timeIntervalSince1970:)) ?? Date()
    }

    private func proposeTaskAsk(
        _ ask: MergeQueue.TaskAsk, _ refusal: MergeQueue.ConfirmationReading.Refusal?, why: String, in controller: MergeQueueController,
        answer: LeadAnswer
    ) {
        let isNew = !controller.taskAsks.contains { $0.number == ask.number && $0.stage == .proposed }
        keep(ask, .proposed, in: controller)
        let repository = controller.queueRepository.ownerAndName
        let isListed = controller.selection.contains(ask.number)
        let isUsers = !controller.nextList.isLeads
        let isAgreed = mergeAsks.yeses[controller.key][ask.number].map { $0.stage == .standing && $0.heads.contains(ask.head ?? "") } == true
        // Where the Lead may start the queue, it is told instead.
        let asksUser = asksUser(about: ask.number, in: controller.key) && !isUsers
        if isNew, asksUser { mergeAsks.usersToAnswer[controller.key, default: []].insert(ask.number) }
        let place = isListed ? "is in the list of \(repository)’s merge queue on the Board"
            : "waits for \(repository)’s merge queue, " + (isUsers ? "whose list is the user’s now: Nirux doesn’t change it"
                : "and joins its list once the queue or the sheet open now is done")
        let warning = controller.isDryRun ? "" : refusal.map {
            ($0.number == nil ? " The queue can’t start yet: " : " The queue’s sheet will warn: ") + $0.reason
        } ?? ""
        let task = workspace(of: ask)
        if isNew, let lead = leadMissionParent(inSpace: controller.projectID), let title = task?.title {
            tellProposer(lead, "“\(MissionPromptText.quoted(title))” proposes its pull request #\(ask.number) for \(repository)’s merge queue. It "
                + (isListed ? "is in the Board’s list" : isUsers ? "isn’t in the Board’s list, which is the user’s now"
                    : "joins the Board’s list once the queue or the sheet open now is done")
                + (warning.isEmpty ? "" : ", not ready as it is, and its agent knows why")
                + (asksUser ? ". Nirux asks the user about it on a card" + (asksAboutProposals(inSpace: controller.projectID)
                    ? ": what else is ready joins it with queue_merge, cadence train, and there is nothing to do for this one."
                    : ", since they said no to an earlier version: there is nothing to do for this one.") : ": queue it with queue_merge, cadence train, together with what else is ready, or leave it to "
                    + "the user."))
        }
        let next = isAgreed && asksUser ? "The user agreed to merge it already: Nirux starts the queue with it as soon as it can go."
            : asksUser ? "nothing merges until the user agrees: Nirux asks them on a card, as soon as it can go. Don’t ask them again."
            : "nothing merges until the user or the Lead starts the queue (\(why))."
        answer("Proposed: #\(ask.number) \(place)\(isAgreed && asksUser ? ". " : ", and ")\(next)\(warning) Say so "
            + (task?.squad == nil ? "in your result. " : "to everyone in your squad. ") + taskQueueEnding(ask, in: controller), false)
    }

    /// The line the agent that asked gets, or another of its squad once that one
    /// has left. An agent that isn't running gets none past an hour, so the Lead
    /// hears of a pull request nobody would put right.
    func tellTaskOutcome(_ outcome: MergeQueue.TaskAsk.Outcome, of ask: MergeQueue.TaskAsk, in controller: MergeQueueController) {
        guard let task = workspace(of: ask), isTaskQueueing(task.id),
              let line = ask.line(on: outcome, repository: controller.queueRepository.ownerAndName, isDryRun: controller.isDryRun)
        else { return }
        let running = ([ask.agentUUID] + (task.squad?.present.map(\.agentUUID) ?? [])).first { isRunning($0, in: task) }
        tellProposer(NewTask.MissionParent(workspaceID: task.id, agentUUID: running ?? ask.agentUUID), line)
        guard case .refused = outcome, running == nil, let lead = leadMissionParent(inSpace: controller.projectID) else { return }
        tellProposer(lead, "The agent of “\(MissionPromptText.quoted(task.title))” isn’t running to read this: " + line)
    }

    // MARK: Rules

    func isTaskQueueing(_ workspaceID: String) -> Bool {
        workspaces.contains {
            $0.id == workspaceID && !$0.isClosing && !$0.isInactive && $0.cloudTask == nil && !$0.startedOutsideNirux && Self.isTask($0)
        }
    }

    /// Nil: Nirux may queue it by itself. The switch is the tasks' own: what the
    /// user allowed the Lead says nothing of them.
    func whyOnlyProposed(_ controller: MergeQueueController, settings: BoardConfig.QueueSettings) -> String? {
        guard controller.client.allowsLeadStart else { return "this build’s queue needs the user’s click" }
        guard hasTeam(inSpace: controller.projectID), mergeRights(inSpace: controller.projectID).contains(.tasksQueue) else {
            return "“Allow tasks to queue their own pull request” is off in Space Settings › Lead"
        }
        do { _ = try askBook(ofSpace: controller.projectID) } catch { return Self.unreadRefusals(error) }
        return MergeQueue.Confirmation.unavailability(of: .train, settings: settings).map { "tasks only ride trains: \($0)" }
    }

    /// As the Lead's queue_merge, code review always asked for: also once the
    /// task's folder has left the branch. `byItself`: `reviewGap` asks for it.
    private func refusal(
        of given: MergeQueue.ConfirmationReading, in controller: MergeQueueController, byItself: Bool
    ) -> MergeQueue.ConfirmationReading.Refusal? {
        var reading = given
        let tasks = controller.local.reviewTasks()
        for index in reading.candidates.indices {
            guard let branch = reading.candidates[index].pullRequest?.headRefName else { continue }
            reading.candidates[index].missingReviews = MergeQueue.missingReviews(
                branch: branch, tasks: tasks + [MergeQueue.ReviewTask(branch: branch, runs: [:])], required: BoardStages.Rules().requiredReviews
            )
        }
        let confirmation = MergeQueue.confirmation(reading)
        if let refusal = reading.unattendedRefusal(confirmation: confirmation, numbers: reading.candidates.map(\.number), cadence: .train,
                                                   allowWithoutLocalReview: byItself) {
            return refusal
        }
        guard controller.takesAdditions, let engine = controller.engine else { return nil }
        return confirmation.entries.lazy.compactMap { entry in
            engine.problem(adding: [entry]).map { MergeQueue.ConfirmationReading.Refusal(number: entry.number, reason: $0) }
        }.first
    }

    /// After a push between two reads, the last one has it.
    private static func head(of candidate: MergeQueue.ConfirmationReading.Candidate) -> String? {
        candidate.details?.head ?? candidate.pullRequest?.headOid
    }

    func reviewGap(of candidate: MergeQueue.ConfirmationReading.Candidate?, in controller: MergeQueueController) -> String? {
        guard let candidate, let branch = candidate.pullRequest?.headRefName, let head = Self.head(of: candidate) else { return nil }
        return MergeQueue.reviewGap(branch: branch, head: head, tasks: controller.local.reviewTasks())
    }

    /// Its agent said yes to another commit, maybe before it read what the review of this one found.
    private func pushSince(_ candidate: MergeQueue.ConfirmationReading.Candidate, in controller: MergeQueueController) -> String? {
        guard let head = Self.head(of: candidate),
              let asked = controller.taskAsks.first(where: { $0.number == candidate.number })?.head, asked != head else { return nil }
        return "it was pushed to since you asked, and its head is now \(MergeQueue.Engine.short(head))."
    }

    // MARK: The next train

    /// At each status refresh, in front or away.
    func runTaskQueues(now: TimeInterval) {
        guard mergeQueueSelectionBusy == nil else { return }
        for controller in mergeQueues.values {
            // A hold ends with the asks it was about, however they ended.
            guard !controller.taskAsks.isEmpty else {
                taskQueueHolds[controller.key] = nil
                continue
            }
            runTaskQueue(controller, now: now)
        }
    }

    private func runTaskQueue(_ controller: MergeQueueController, now: TimeInterval) {
        if !controller.isRunning, controller.taskAsks.contains(where: { $0.stage == .queued }) {
            // Another Nirux may run the queue that has them.
            if controller.runsElsewhere { controller.reloadSavedIfStale() } else { controller.refreshSavedForLead() }
            controller.settleTaskAsks()
        }
        dropAsksOfClosedTasks(controller)
        let keptBack = controller.taskAsks.filter { $0.stage == .due && isKeptBack($0.number, in: controller.key) }
        if !keptBack.isEmpty { controller.proposeTaskAsks(Set(keptBack.map(\.number))) }
        listTaskAsks(controller)
        askAboutProposals(controller, now: now)
        let key = controller.key
        let due = controller.taskAsks.filter { $0.stage == .due }
        guard let departure = MergeQueue.TaskAsk.departure(of: due) else { return taskQueueHolds[key] = nil }
        guard let board = projectBoardLocation(projectID: key.projectID)?.board,
              let section = board.sections.first(where: { board.repository(of: $0)?.gitHub == key.repository }),
              let settings = board.loaded(for: section)?.queueSettings, settings.gitHubRepository == key.repository
        else { return holdTaskAsks(controller, "The space’s Board is closed, or its queue isn’t set up.", now: now) }
        if let why = whyOnlyProposed(controller, settings: settings) {
            return holdTaskAsks(controller, "Nothing leaves by itself: \(why).", now: now)
        }
        if !controller.takesAdditions, let reason = taskTrainHold(controller) { return holdTaskAsks(controller, reason, now: now) }
        let readAgainAt = taskQueueHolds[key]?.readAgainAt
        if readAgainAt == nil { taskQueueHolds[key] = nil }
        guard readAgainAt.map({ $0 <= now }) ?? true, controller.takesAdditions || departure <= now else { return }
        // Another Nirux may have run this queue since.
        controller.refreshSavedForLead()
        guard controller.takesAdditions || taskTrainHold(controller) == nil else { return }
        _ = readQueuePreflight(controller, board: board, section: section, settings: settings, numbers: due.map(\.number),
                               cadence: .train) { [self] reading, problem in
            // A Stop, or the train's end, meanwhile: the next pass looks again.
            guard whyOnlyProposed(controller, settings: settings) == nil,
                  controller.takesAdditions || (departure <= now && taskTrainHold(controller) == nil) else { return }
            guard let reason = problem ?? queueTaskAsks(as: reading, in: controller) else { return taskQueueHolds[key] = nil }
            holdTaskAsks(controller, reason, now: now, readAgainAt: now + TaskQueueHold.retry)
        }
    }

    /// Its agent may have said it leaves by itself.
    private func dropAsksOfClosedTasks(_ controller: MergeQueueController) {
        let closed = controller.taskAsks.filter { $0.stage != .queued && !isTaskQueueing($0.workspaceID) }
        guard !closed.isEmpty else { return }
        controller.dropTaskAsks(where: closed.contains)
        let onCard = Self.versions(openMergeAsk(in: controller.key)?.lines).map(\.number)
        dropProposals(Set(closed.map(\.number)), in: controller.key)
        let due = closed.filter { $0.stage == .due && !onCard.contains($0.number) }.map { "#\($0.number)" }.joined(separator: ", ")
        guard !due.isEmpty, let lead = leadMissionParent(inSpace: controller.projectID) else { return }
        tellProposer(lead, "The task that queued \(due) of \(controller.queueRepository.ownerAndName) was closed before its train: nothing leaves "
            + "by itself any more. If it is still open and meant to merge, queue it with queue_merge, or leave it to the user.")
    }

    private func holdTaskAsks(_ controller: MergeQueueController, _ reason: String, now: TimeInterval, readAgainAt: TimeInterval? = nil) {
        let last = taskQueueHolds[controller.key]
        let since = last?.since ?? now
        let tells = last?.isTold != true && now - since >= TaskQueueHold.retry
        taskQueueHolds[controller.key] = TaskQueueHold(reason: reason, since: since, readAgainAt: readAgainAt, isTold: last?.isTold == true || tells)
        guard tells, let lead = leadMissionParent(inSpace: controller.projectID) else { return }
        let numbers = controller.taskAsks.filter { $0.stage == .due }.map { "#\($0.number)" }.joined(separator: ", ")
        tellProposer(lead, "Queued by their tasks, \(numbers) of \(controller.queueRepository.ownerAndName) can’t leave by themselves yet: "
            + "merge_queue_status says why.")
    }

    /// Why no train starts by itself now: its next Start is a person's.
    private func taskTrainHold(_ controller: MergeQueueController) -> String? {
        if controller.isRunning { return "The queue that runs takes no more pull requests." }
        if controller.runsElsewhere { return "Another Nirux runs this queue." }
        if controller.isRepositoryBusy(controller.queueRepository) { return "Another space’s queue works on this repository." }
        if !controller.nextList.isLeads { return "The Board’s list is the user’s: it joins the train they start." }
        guard let saved = controller.saved, saved.needsAPerson, !startsByItself(controller, by: .tasksQueue) else { return nil }
        return if let train = saved.resumableTrain {
            "\(train.name) is left to resume: the user or the Lead goes on with it."
        } else {
            "The last queue stopped (\(saved.stopReason?.kind.rawValue ?? "unknown")): the user or the Lead starts the next one."
        }
    }

    /// One train for all that can ride: returns why some, or all, still wait.
    private func queueTaskAsks(as given: MergeQueue.ConfirmationReading, in controller: MergeQueueController) -> String? {
        // GitHub answered nothing.
        guard !given.candidates.isEmpty else { return refusal(of: given, in: controller, byItself: true)?.reason }
        let due = Set(controller.taskAsks.filter { $0.stage == .due && !isKeptBack($0.number, in: controller.key) }.map(\.number))
        var reading = given
        reading.candidates.removeAll { !due.contains($0.number) }
        var hold: String?
        while !reading.candidates.isEmpty {
            guard let refusal = refusal(of: reading, in: controller, byItself: true) else {
                // Last: what else it needs may take a push, and that another review.
                let gaps = reading.candidates.compactMap { candidate in
                    (reviewGap(of: candidate, in: controller) ?? pushSince(candidate, in: controller)).map { (candidate.number, $0) }
                }
                guard let (number, why) = gaps.first else { break }
                reading.candidates.removeAll { $0.number == number }
                controller.refuseTaskAsk(number, isOpen: true, why: why)
                continue
            }
            guard let index = reading.candidates.firstIndex(where: { $0.number == refusal.number }) else { return refusal.reason }
            let candidate = reading.candidates.remove(at: index)
            if candidate.isUnsettled(settings: reading.settings) {
                hold = refusal.reason
            } else {
                controller.refuseTaskAsk(candidate.number, isOpen: candidate.pullRequest?.isOpen == true)
            }
        }
        let numbers = reading.candidates.map(\.number)
        guard !numbers.isEmpty else { return hold }
        let isAddition = controller.takesAdditions
        let pass = MergePass.rights([.tasksQueue])
        if let refusal = isAddition ? controller.addUnattended(reading, numbers: numbers, by: .task, allowWithoutLocalReview: true, pass: pass)
            : controller.startUnattended(reading, numbers: numbers, cadence: .train, by: .task, allowWithoutLocalReview: true, pass: pass) {
            return refusal.message
        }
        dismissedMergeQueueNotices.remove(controller.key)
        mergeQueueDidChange(projectID: controller.projectID)
        if isAddition { forecastNextTrain(controller) }
        return hold
    }
}
