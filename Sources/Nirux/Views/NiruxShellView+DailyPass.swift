import AppKit

// MARK: - The daily pass (docs/design/daily-pass.md)

/// The Lead's `record_review` and `daily_pass`: what its reviews found,
/// kept for the space (ReviewFindings), and what happened in the space
/// since its last pass (DailyPass), from Nirux's own records and GitHub;
/// the daily line Nirux types into each Lead once its pass is due, and the
/// note its row shows after.
extension NiruxShellView {
    /// Any task of the space, as `set_task_context` reaches them.
    func leadRecordReview(_ arguments: [String: Any], in space: WorkspaceProfile, lead leadID: String, answer: @escaping LeadAnswer) {
        let name = LeadTools.string(arguments, "task") ?? ""
        guard let task = spaceTask(name, in: space) else { return answer(noSpaceTask(name, in: space), true) }
        let title = MissionPromptText.quoted(task.title)
        if leadMission(of: task, lead: leadID) == nil, let refusal = leadRefusal(for: task, title: title) { return answer(refusal, true) }
        guard ReviewFindings.lines.fileURL(spaceID: space.id) != nil else { return answer("This space can’t keep review findings.", true) }
        let findings: [ReviewFindings.Finding]
        switch ReviewFindings.findings(arguments["findings"]) {
        case .success(let read): findings = read
        case .failure(let refusal): return answer(refusal.reason, true)
        }
        let commit = LeadTools.string(arguments, "commit")?.lowercased()
        guard commit?.wholeMatch(of: /[0-9a-f]{40}/) != nil || commit == nil else {
            return answer("Nothing was recorded. commit is a full SHA, 40 characters.", true)
        }
        let review = ReviewFindings.Review(
            findings: findings, workspace: task.id, branch: task.gitContext?.branchName,
            missionBranch: (leadMission(of: task, lead: leadID) ?? ownMission(of: task))?.branch,
            folderOrTitle: task.taskFolder ?? task.title, pullRequest: task.prInfo?.number,
            repository: repositoryAnchor(of: task, in: space)?.folder
        )
        ReviewFindings.record(review, spaceID: space.id) { [weak self, weak task] outcome in
            switch outcome {
            case .recorded(let entry, let kinds):
                let reply = ReviewFindings.answer(for: entry, title: title, kinds: kinds)
                guard findings.isEmpty, let self, let task else { return answer(reply, false) }
                // As a review the hooks saw, on the branch the task is on. Without
                // its commit, the task's HEAD stands for it, and may have moved since.
                GitDetect.contextAsync(at: task.cwd, startFolder: nil) { [weak self, weak task] result in
                    let folder: GitContext? = if case .observed(let context) = result { context } else { nil }
                    guard let head = folder?.identity.head ?? commit, let self, let task else { return answer(reply, false) }
                    let reviewed = commit ?? head
                    // One of another commit counts for it, as older than the HEAD's own, which stays the latest.
                    let isOlder = reviewed != head && task.reviewRuns[.codeReview]?.head == head
                    if task.recordReviewPasses(
                        [.codeReview], head: reviewed, branch: (folder ?? task.gitContext)?.branchName, at: isOlder ? 0 : entry.time, isFinished: commit != nil
                    ) {
                        self.updateSidebar()
                        self.saveState()
                    }
                    answer(reply, false)
                }
            case .notRecorded(let reason): answer("Nothing was recorded. " + reason, true)
            }
        }
    }

    /// Reads GitHub off the main thread, then answers the digest, marks
    /// its window read (unless GitHub may answer next time), and keeps the
    /// note the Lead's row shows.
    func leadDailyPass(in space: WorkspaceProfile, lead: WorkspaceState, store: MissionStore = .shared, answer: @escaping LeadAnswer) {
        guard store.ensureLoaded() else { return answer("The Mission ledger could not be read. Try again.", true) }
        let state = dailyPassState(inSpace: space.id)
        if let page = state.nextWaitPage { return continueWaitPage(page, in: space, missions: store.missions, answer: answer) }
        let (window, next) = state.reading(now: Date().timeIntervalSince1970)
        gatherDailyPassFacts(in: space, lead: lead, window: window, ledger: store.missions) { [weak self] facts in
            guard let self, let facts else { return answer("This space keeps no daily pass.", true) }
            let digest = DailyPass.digest(facts)
            let readsAgain = self.dailyPassRereads[space.id, default: DailyPass.Rereads()].readsAgain(facts.readsAgain)
            // On what holds now: a check may have saved meanwhile.
            let current = self.dailyPassState(inSpace: space.id)
            guard current.nextWaitPage == nil, current.waitsThrough == state.waitsThrough else {
                return answer("Another daily pass advanced. Call daily_pass again.", true)
            }
            var saved = current.afterReading(next, readsAgain: readsAgain, note: facts.note(at: window.end), readUntil: digest.readUntil)
            saved.listedTasks = digest.listed
            saved.nextWaitPage = digest.nextWaitPage
            saved.waitsThrough = window.end
            guard self.saveDailyPassState(saved, spaceID: space.id) else { return answer("Could not save this daily pass. Try again.", true) }
            answer(digest.text, false)
        }
    }

    private func continueWaitPage(_ page: DailyPass.WaitPage, in space: WorkspaceProfile, missions: [Mission], answer: @escaping LeadAnswer) {
        let read = dailyWaitsReader(in: space, window: page.window, missions: missions)
        let id = space.id
        let directory = Persistence.stateDirectory
        Self.offMain({
            let findings = ReviewFindings.lines.queue.sync { ReviewFindings.lines.load(spaceID: id, stateDirectory: directory) }
            return TaskThread.Store.queue.sync { page.read(read(findings)) }
        }) { [weak self] result in
            guard let self else { return }
            var state = self.dailyPassState(inSpace: id)
            guard state.nextWaitPage == page else { return answer("Another daily pass advanced. Call daily_pass again.", true) }
            state.nextWaitPage = result.next
            guard self.saveDailyPassState(state, spaceID: id) else { return answer("Could not save this daily pass. Try again.", true) }
            answer(result.text, false)
        }
    }

    /// Writes a space's pass and shows it, unless the space was deleted
    /// meanwhile. One that can't be written stays as it was, and the
    /// checks wait `DailyPass.retryAfter` before trying again.
    @discardableResult
    func saveDailyPassState(_ state: DailyPassState, spaceID: String, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard profiles.contains(where: { $0.id == spaceID }) else { return false }
        do {
            try state.save(spaceID: spaceID)
        } catch {
            NiruxDebugLog.log("Daily pass: couldn't record the pass: \(error)")
            dailyPassRetryAt[spaceID] = now + DailyPass.retryAfter
            return false
        }
        dailyPassStates[spaceID] = state
        updateSidebar()
        refreshSpaceSettingsLead()
        return true
    }

    /// What happened in the space in the window, read off the main thread
    /// for GitHub; nil for a space that keeps no pass.
    func gatherDailyPassFacts(
        in space: WorkspaceProfile, lead: WorkspaceState, window: DailyPass.Window, ledger: [Mission],
        completion: @escaping @MainActor @Sendable (DailyPass.Facts?) -> Void
    ) {
        guard let briefURL = SpaceBrief.briefURL(spaceID: space.id) else { return completion(nil) }
        // Its workspaces closed since, by the sessions they held, too; not
        // one open in another space now.
        let open = workspaces.filter { $0.profileID == space.id }.map(\.id)
        let elsewhere = Set(workspaces.filter { $0.profileID != space.id }.map(\.id))
        let members = Set(open).union(sessionLedger.sessions(inSpace: space.id).compactMap(\.workspaceID).filter { !elsewhere.contains($0) })
        let missions = ledger.filter { mission in
            mission.parentWorkspaceID == lead.id || members.contains(mission.childWorkspaceID) || members.contains(mission.parentWorkspaceID)
        }
        let waitWindow = dailyPassState(inSpace: space.id).waitWindow(for: window)
        let ciStore = ciTriageCenter.store
        let leadID = lead.id
        let base = DailyPass.Facts(
            spaceName: space.name, window: window, findings: [], repositories: [], triagedRuns: [], flakyTests: [], waitWindow: waitWindow,
            missions: DailyPass.missionFacts(missions, window: window),
            proposals: RuleProposalStore(spaceID: space.id)?.load().proposals ?? [],
            briefRules: LearnedRules.learnedRules(in: LearnedRules.briefText(at: briefURL)),
            planLines: dayPlans.reading(ofSpace: space.id)?.morningLines(limit: 6) ?? []
        )
        let folders = BoardSections.repositoryAnchors(space.anchors).compactMap(\.folder)
        let tasks = dailyPassTasks(in: space, lead: lead)
        let reported = Set(dailyPassState(inSpace: space.id).listedTasks ?? [])
        let read = tasks.map { (folder: $0.folder, repository: $0.repository) }
        let mergedSince = DailyPass.mergedSince(tasks.map(\.activity), window: window)
        let waits = dailyWaitsReader(in: space, window: waitWindow, missions: missions)
        Self.readDailyPassSources(folders: folders, tasks: read, spaceID: space.id, window: window, mergedSince: mergedSince, waits: waits) { reads, threadWaits in
            var facts = base
            facts.threadWaits = threadWaits
            facts.findings = reads.findings
            facts.repositories = reads.repositories
            (facts.triagedRuns, facts.flakyTests) = DailyPass.ciFacts(ciStore, repositories: reads.repositories.map(\.name), window: window)
            facts.tasks = DailyPass.tasks(tasks.map { ($0.activity, $0.repository) }, with: reads)
            facts.reported = reported
            facts.checklistReach = ReviewChecklist.reached(reads.checklistReaches, in: window)
            // Its own it knows.
            facts.environmentFlags = reads.environmentFlags.filter { $0.task != leadID }
            completion(facts)
        }
    }

    private func dailyWaitsReader(
        in space: WorkspaceProfile, window: DailyPass.Window, missions: [Mission]
    ) -> @Sendable ([ReviewFindings.Entry]) -> [DailyPass.ThreadWaits] {
        let id = space.id
        let live = workspaces.filter { $0.profileID == id && !$0.isClosing && !$0.startedOutsideNirux && keepsThread($0) }
            .map { DailyPass.LiveThread(id: $0.id, title: $0.title, context: threadContext(of: $0)) }
        let excluded = Set(workspaces.filter { $0.profileID != id || $0.startedOutsideNirux }.map(\.id))
        let directory = Persistence.stateDirectory
        return { findings in
            DailyPass.readThreadWaits(spaceID: id, live: live, excluding: excluded, missions: missions,
                                      findings: findings, window: window, directory: directory)
        }
    }

    /// list_tasks' tasks as the pass reads them, archived ones and plain
    /// checkouts aside (the Lead's own tasks stay), each with its folder and
    /// its repository's.
    private func dailyPassTasks(
        in space: WorkspaceProfile, lead: WorkspaceState
    ) -> [(activity: DailyPass.TaskActivity, folder: String, repository: String?)] {
        let snapshot = ProcessSnapshot()
        let store = MissionStore.shared
        let parentTitles = Dictionary(
            workspaceStore.namedParents(in: space.id).map { (workspaces[$0.key].id, workspaces[$0.value].title) },
            uniquingKeysWith: { first, _ in first }
        )
        return workspaceStore.visibleWorkspaceIndices(in: space.id).map { workspaces[$0] }.compactMap { task in
            let own = store.missions.filter { $0.childWorkspaceID == task.id }
            let leads = own.filter { $0.parentWorkspaceID == lead.id && $0.oneWay != true }
            guard !task.isLead, !task.isInactive, !task.isClosing, !leads.isEmpty || Self.isTask(task) else { return nil }
            let question = leads.max(by: { $0.createdAt < $1.createdAt }).flatMap { mission in
                store.waitingQuestion(childWorkspaceID: task.id, childAgentUUID: mission.childAgentUUID)?.event
            }
            let waiting = agentReadings(of: task, snapshot: snapshot).first(where: \.needsUser)
            let activity = DailyPass.TaskActivity(
                id: task.id, title: task.title, branch: task.gitBranch, parentTitle: parentTitles[task.id],
                notYours: leads.isEmpty ? Self.notYours(startedByAgent: task.startedByAgent) : nil, isFolderTask: task.isFolderTask,
                isImported: task.isImported,
                isResident: task.isResident,
                waitsOnUser: waiting.map { $0.dialog ?? "in its terminal" },
                question: question.map {
                    DailyPass.TaskActivity.Question(id: $0.id, handedToUser: $0.handedToUserBecause != nil, isDismissed: $0.dismissedAt != nil)
                },
                pullRequest: task.prInfo, pullRequestReadAt: task.pullRequestReadAt, lastTurnAt: task.lastActivityAt,
                resultAt: DailyPass.resultAt(own), keptInTasksAt: task.keptInTasksAt,
                mergedAt: task.pullRequestReadAt == nil ? task.lastMergedAt : nil
            )
            return (activity, task.cwd, repositoryAnchor(of: task, in: space)?.folder)
        }
    }

    // MARK: The daily line

    /// Whether a Lead's agent column may take the daily line now, and
    /// typing it there: tests replace them.
    typealias DailyPassQuietCheck = @MainActor (ColumnState) -> Bool
    typealias DailyPassSend = @MainActor (ColumnState, String) -> Void

    /// Once a minute on the app's shell, with the kept agents' wakes; the
    /// user's absence counts from the Mac's last wake, its screens' wake or
    /// their unlock at the earliest: one of them may mean the user is back,
    /// in another app.
    func startDailyPassWatch() {
        guard dailyPassTimer == nil else { return }
        dailyPassTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkDailyPasses()
                self?.checkAgentWakes()
            }
        }
        dailyPassTimer?.tolerance = 5
        let system = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let wakes: [(NotificationCenter, Notification.Name)] = [
            (system, NSWorkspace.didWakeNotification), (system, NSWorkspace.screensDidWakeNotification),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"))
        ]
        dailyPassWakeObservers = wakes.map { center, name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dailyPassWokeAt = Date().timeIntervalSince1970 }
            }
        }
    }

    /// For each space whose Lead has the daily pass on and due, once it is
    /// quiet: reads what happened, then types the daily line if anything
    /// did, else marks the pass checked. Quiet is asked again after the
    /// read: GitHub takes seconds.
    func checkDailyPasses(
        now: TimeInterval = Date().timeIntervalSince1970, store: MissionStore = .shared, isQuiet: DailyPassQuietCheck? = nil, send: DailyPassSend? = nil
    ) {
        let quiet = isQuiet ?? { [weak self] column in self?.dailyPassIsQuiet(column) == true }
        for lead in workspaces where lead.isLead && !lead.isClosing && !dailyPassChecks.contains(lead.profileID) {
            guard let space = profiles.first(where: { $0.id == lead.profileID }), dailyPassIsDue(inSpace: space.id, now: now),
                  let column = dailyPassColumn(of: lead), quiet(column)
            else { continue }
            guard store.ensureLoaded() else {
                dailyPassRetryAt[space.id] = now + DailyPass.retryAfter
                continue
            }
            dailyPassChecks.insert(space.id)
            let window = dailyPassState(inSpace: space.id).reading(now: now, extending: false).window
            gatherDailyPassFacts(in: space, lead: lead, window: window, ledger: store.missions) { [weak self] facts in
                guard let self else { return }
                self.dailyPassChecks.remove(space.id)
                // Read again: the user, a pass or the Lead's end may have come meanwhile.
                guard let facts, self.dailyPassIsDue(inSpace: space.id, now: now),
                      self.workspaces.contains(where: { $0 === lead && !$0.isClosing }), self.dailyPassColumn(of: lead) === column
                else { return }
                var next = self.dailyPassState(inSpace: space.id)
                let readsAgain = self.dailyPassRereads[space.id, default: DailyPass.Rereads()].readsAgain(facts.readsAgain)
                let hasNews = facts.needsPass || next.nextWaitPage != nil
                if readsAgain && !hasNews {
                    self.dailyPassRetryAt[space.id] = now + DailyPass.retryAfter
                } else if !hasNews {
                    // The window is read: the next pass starts there.
                    (next.start, next.end, next.checkedAt) = (window.start, window.end, now)
                    self.saveDailyPassState(next, spaceID: space.id, now: now)
                } else if quiet(column) {
                    next.typedAt = now
                    // Never read yet: the next pass starts where this one did.
                    if next.end == nil { (next.start, next.end) = (window.start, window.start) }
                    // Recorded first: one that can't be would be typed again.
                    guard self.saveDailyPassState(next, spaceID: space.id, now: now) else { return }
                    if let send { send(column, DailyPass.prompt) } else { self.typeDailyPassLine(into: column) }
                }
            }
        }
    }

    /// The space's pass is on and due, and not waiting to retry.
    private func dailyPassIsDue(inSpace spaceID: String, now: TimeInterval) -> Bool {
        guard let defaults = SpaceDefaultsStore(spaceID: spaceID)?.load().defaults, defaults.dailyPassIsOn,
              (dailyPassRetryAt[spaceID] ?? 0) <= now
        else { return false }
        return DailyPass.isDue(dailyPassState(inSpace: spaceID), hour: defaults.dailyPassHour, now: now)
    }

    /// The column the Lead's Claude runs in.
    private func dailyPassColumn(of lead: WorkspaceState) -> ColumnState? {
        let agentUUID = leadMissionParent(inSpace: lead.profileID)?.agentUUID
        return lead.columns.first { !$0.isClosing && $0.agentUUID != nil && $0.agentUUID == agentUUID }
    }

    /// The Lead's prompt free with no question for the user, its last hook
    /// event `DailyPass.leadIdle` ago, nothing waiting to be typed into it
    /// (a Mission message, a Lead notice, a rule decision), the user away
    /// since the Mac woke, at least.
    func dailyPassIsQuiet(_ column: ColumnState) -> Bool {
        guard let pty = column.pty, let lead = workspaces.first(where: { $0.columns.contains { $0 === column } }) else { return false }
        let now = Date().timeIntervalSince1970
        let snapshot = ProcessSnapshot()
        let free = pty.acceptsMissionMessage(runningSince: now, snapshot: snapshot)
            && pty.agentQuestion(foreground: pty.foregroundProcess(snapshot: snapshot)) == nil
        let proposals = ruleProposals(inSpace: lead.profileID)
        let waiting = MissionStore.shared.pendingPromptDeliveries(now: now).contains { missionRecipient(of: $0) === column }
            || pendingLeadNotices.contains { notice in
                notice.workspaceID == lead.id && notice.agentUUID == column.agentUUID
                    && now - notice.queuedAt < MissionEventCLI.parentMessageLifetime
            }
            // Decisions a newer Nirux's file keeps are never told.
            || proposals.readOnlyReason == nil && !proposals.toTell.isEmpty
        return DailyPass.isQuiet(
            promptFree: free, lastHookAt: pty.lastAgentHookAt, messageWaiting: waiting,
            awaySince: catchUpState.tracker.awaySince.map { max($0, dailyPassWokeAt) }, now: now
        )
    }

    private func typeDailyPassLine(into column: ColumnState) {
        guard let (lead, _, _) = liveColumn(where: { $0 === column }), let pty = column.pty,
              let front = pty.foregroundProcess(snapshot: ProcessSnapshot()) else { return }
        typeLine(DailyPass.prompt, into: pty, of: front, what: "the daily pass", for: lead.title)
        missionWaits.noteTyped(into: column, at: Date().timeIntervalSince1970)
    }

    // MARK: The note

    /// The Lead row's line for a day after its space's last pass: its
    /// counts, and the rules proposed since.
    func dailyPassNote(inSpace spaceID: String, now: TimeInterval = Date().timeIntervalSince1970) -> String? {
        guard let note = dailyPassState(inSpace: spaceID).note, now - note.at < DailyPass.noteLifetime else { return nil }
        return "Daily pass · " + dailyPassCounts(note, spaceID: spaceID)
    }

    /// Space Settings › Lead's "Last pass" line; nil before any.
    func lastDailyPassText(inSpace spaceID: String) -> String? {
        let state = dailyPassState(inSpace: spaceID)
        if let note = state.note, note.at >= state.checkedAt ?? 0 {
            return "Last pass: \(DailyPass.clock(note.at)) · " + dailyPassCounts(note, spaceID: spaceID)
        }
        return state.checkedAt.map { "Last pass: \(DailyPass.clock($0)) · nothing had happened" }
    }

    /// A space's pass, read once, then kept by `saveDailyPassState` (the
    /// sidebar asks several times a second).
    func dailyPassState(inSpace spaceID: String) -> DailyPassState {
        if let state = dailyPassStates[spaceID] { return state }
        let state = DailyPassState.load(spaceID: spaceID)
        dailyPassStates[spaceID] = state
        return state
    }

    private func dailyPassCounts(_ note: DailyPass.Note, spaceID: String) -> String {
        DailyPass.noteCounts(note, rulesProposed: DailyPass.rulesProposed(ruleProposals(inSpace: spaceID).proposals, in: note))
    }

    // MARK: Space Settings › Lead

    func setDailyPass(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.leadDailyPass = on ? nil : false }
        refreshSpaceSettingsLead()
    }

    func setDailyPassHour(_ hour: Int, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.leadDailyPassHour = hour == DailyPass.defaultHour ? nil : hour }
        refreshSpaceSettingsLead()
    }

    /// The space's GitHub repositories (each repository's base remote) and
    /// what GitHub says of them in the window, its recorded reviews, its
    /// repositories' base branches and its tasks' last commits off them.
    nonisolated private static func readDailyPassSources(
        folders: [String], tasks: [(folder: String, repository: String?)], spaceID: String, window: DailyPass.Window,
        mergedSince: TimeInterval?, waits: @escaping @Sendable ([ReviewFindings.Entry]) -> [DailyPass.ThreadWaits],
        completion: @escaping @MainActor @Sendable (DailyPass.Reads, [DailyPass.ThreadWaits]) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let reads = folders.map { ($0, GitHubBaseRemote.read(at: $0)) }
            let remotes = DailyPass.repositories(from: reads)
            var reports = DailyPass.readGitHub(
                remotes.gitHub.map(\.name), window: window, mergedSince: mergedSince, gh: GitHub.CLI.installed
            )
            for index in reports.indices { reports[index].folders = remotes.gitHub[index].folders }
            reports += remotes.unread
            let findings = ReviewFindings.lines.queue.sync {
                ReviewFindings.lines.trim(spaceID: spaceID)
                return ReviewFindings.lines.load(spaceID: spaceID)
            }
            let threadWaits = TaskThread.Store.queue.sync { waits(findings) }
            let bases = DailyPass.baseBranches(reads)
            let commits = DailyPass.commitTimes(tasks.map { ($0.folder, $0.repository.flatMap { bases[$0]?.ref }) })
            let read = DailyPass.Reads(
                repositories: reports, findings: findings, commits: commits, bases: bases,
                checklistReaches: ReviewChecklist.reaches.load(spaceID: spaceID),
                environmentFlags: SpaceKnowledge.environmentFlags(spaceID: spaceID)
            )
            DispatchQueue.main.async { @MainActor in completion(read, threadWaits) }
        }
    }
}
