import AppKit

// MARK: - Sidebar, Git, PR, Terminal Redraw, Status Bar

extension NiruxShellView {
    func updateSidebar(snapshot: ProcessSnapshot? = nil, at date: Date = Date()) {
        dropTurnEndsLeftBehind()
        let snapshot = snapshot ?? ProcessSnapshot()
        showCloudStandings(snapshot: snapshot)
        defer {
            dismissPlaceIfStale()
            productRegister?.refreshSessions(snapshot: snapshot)
        }
        noteShown(snapshot)
        let now = date.timeIntervalSince1970
        runQuotaHandoffs(snapshot: snapshot, now: now)
        runCompactsAtTurnEnd(snapshot: snapshot)
        let processTableRead = !snapshot.isEmpty
        // The store's order: the sidebar lists Finished apart itself, and drags count in this order.
        let visibleIndices = workspaceStore.visibleWorkspaceIndices
        let parents = workspaceStore.activeParents(in: activeProfileID)
        let (foregroundProcesses, invalidatedSessionBinding) = followForegroundProcesses(snapshot: snapshot, now: now)
        let approvalHolds = releaseApprovalsNotHeld()
        followReviewPasses(snapshot: snapshot)
        // The user is there to read: Nirux in front, and nothing the
        // catch-up card counts as away (a shell that doesn't follow the
        // system, a test's, goes by the first).
        lazy var userIsThere = sideEffects.appIsActive()
            && (!catchUpState.followsSystem || awayConditionsNow().subtracting([.appActive]).isEmpty)
        let missionQuestions = missionQuestions(foreground: { foregroundProcesses[ObjectIdentifier($0)] }, now: now)
        noteMissionQuestionHandOffs(missionQuestions)
        requestsState.handedOff = handedOffQuestions(missionQuestions)
        // Seen ones no longer handed off are forgotten.
        requestsState.seenHandedOff.formIntersection(requestsState.handedOff.values.map(\.question.questionID))
        let appIsActive = sideEffects.appIsActive()
        var readALast = false
        let missions = Dictionary(grouping: MissionStore.shared.missions, by: \.childWorkspaceID)
        let leads = Dictionary(workspaces.filter(\.isLead).map { ($0.id, $0.profileID) }) { first, _ in first }
        let askQuestions = askQuestions
        let mergeReceipts = mergeReceipts
        let ruleOffers = ruleOffers(inSpaces: Set(visibleIndices.map { workspaces[$0].profileID }))
        var built = visibleIndices.map { index in
            let workspace = workspaces[index]
            let isActive = index == activeWSIndex
            let leadTerminal = workspace.leadTerminal
            let colInfos = workspace.columns.enumerated().map { colIndex, col in
                let isInFront = place == nil && colIndex == workspace.keyboardIndex && isActive
                // The view of one of its agents hides the terminal.
                let isUserFocused = isInFront && col.agentView == nil
                // Its question read on screen: its column in front, the
                // user there. Next Waiting Task goes to it after the others.
                if isUserFocused, col.pty?.agentHasUnseenQuestion == true, userIsThere { col.pty?.noteAgentQuestionSeen() }
                // A Mission question handed to the user, read on screen the
                // same way: it stands after the waits not seen yet.
                if isUserFocused, userIsThere, let question = requestsState.handedOff[col.id]?.question {
                    requestsState.seenHandedOff.insert(question.questionID)
                }
                let foregroundProcess = foregroundProcesses[ObjectIdentifier(col)]
                let agentStatus = col.pty?.agentStatus(
                    foregroundProcess: foregroundProcess,
                    isUserFocused: isUserFocused,
                    processTableRead: processTableRead,
                    claudeFiredHooks: foregroundProcess.map { col.claudeHooksFired(inFront: $0, snapshot: snapshot) } ?? false
                ) ?? .idle
                if let reason = col.pty?.takeLateSignInAlert(isUserFocused: isUserFocused && appIsActive) {
                    col.notifyAgentAttention(reason: reason)
                }
                var info = sidebarColumnInfo(
                    col, at: colIndex, in: workspace, isUserFocused: isInFront, agentStatus: agentStatus, foregroundProcess: foregroundProcess,
                    approvalHold: approvalHolds[ObjectIdentifier(col)], missionQuestion: missionQuestions[ObjectIdentifier(col)],
                    // The dialog the user is looking at needs no copy on
                    // its row: its one line, as for any dialog.
                    showsDialog: !(isUserFocused && appIsActive), snapshot: snapshot, now: now,
                    waitingMessages: missionWaits.shown[col.id]
                )
                info.isLeadTerminal = col === leadTerminal
                info.contextOffer = contextOffer(
                    for: col, in: workspace, foreground: foregroundProcess, atRest: info.isAtRest, snapshot: snapshot, now: now
                )
                return info
            }
            var info = sidebarWorkspaceInfo(
                at: index, columns: colInfos, isActive: isActive, parentTitle: parents[index].map { workspaces[$0].title }, snapshot: snapshot
            )
            let read = workspace.squadPosition.readThrough
            info.squad = sidebarSquad(workspace, foregrounds: foregroundProcesses,
                                      reading: isActive && workspace.isThreadFocused && place == nil && userIsThere && window?.isKeyWindow == true)
            if workspace.squadPosition.readThrough != read { readALast = true }
            info.ask = askQuestions[workspace.id]
            info.mergeReceipts = mergeReceipts[workspace.id] ?? []
            info.ruleOffer = ruleOffers[workspace.id]
            info.handoff = rowHandoffOffer(of: workspace, isActive: isActive, snapshot: snapshot)
            info.finish = finish(of: workspace, missions: missions[workspace.id] ?? [], leads: leads, now: now)
            if info.finish != nil {
                info.unpushedCommits = Self.countsCommits(workspace) ? workspace.unpushed.count : 0
                info.hasUncommittedChanges = workspace.gitContext?.identity.isDirty == true
            }
            if workspace.isLead {
                let foreground = leadTerminal.flatMap { foregroundProcesses[ObjectIdentifier($0)] }
                info.leadLaunchIssue = leadLaunchIssue(in: workspace, foreground: foreground, snapshot: snapshot)
                info.keepsOlderLeadOptions = info.leadLaunchIssue == .olderOptions && keepsOlderOptions(workspace, foreground: foreground)
                info.offersAntigravityRelaunch = leadTerminal?.offersAntigravityRelaunch(foreground: foreground) == true
            }
            return info
        }
        // Opening a terminal from a folded group doesn't show its private result.
        if isSidebarExpanded, activeWorkspace?.last?.state == .unread, userIsThere,
           let index = built.firstIndex(where: \.isActive), SidebarSquadListing(built).foldedSelection == nil,
           workspaces[built[index].index].last?.read() == true {
            built[index].last?.isNew = false
            readALast = true
        }
        // Kept: a relaunch doesn't bring its dot back.
        if readALast { saveState(snapshot: snapshot) }
        tickHiddenSpaceAgents(
            visibleIndices: visibleIndices, foregroundProcesses: foregroundProcesses, processTableRead: processTableRead,
            snapshot: snapshot
        )
        // What blocks each column on the user, read once for the terminal
        // headers and the other spaces' marks.
        var blockedWaits: [ObjectIdentifier: AgentWait] = [:]
        for workspace in workspaces {
            for column in workspace.columns {
                if let wait = column.pty?.agentBlockedWait(
                    now: now, waitThreshold: stuckAgentWaitThreshold,
                    foreground: column.shownProcess(inFront: foregroundProcesses[ObjectIdentifier(column)], snapshot: snapshot)
                ) {
                    blockedWaits[ObjectIdentifier(column)] = wait
                }
            }
        }
        // Every Board reads its tasks before the rows draw: a row shows its
        // line's station.
        let stages = readProjectBoards(snapshot: snapshot, now: now, pass: SidebarPassReadings(
            infos: built, foregroundProcesses: foregroundProcesses, approvalHolds: approvalHolds, missionQuestions: missionQuestions
        ))
        // The day plan's steps: every reader of a row's summary sees the same state.
        let reading = dayPlans.reading(ofSpace: activeProfileID, at: date)
        let plan = reading?.active
        let steps = plan.map(SidebarView.steps(in:)) ?? [:]
        let pulls = sessionPullRequests(in: activeProfileID)
        let infos = built.map { info in
            var info = info
            info.pullSummary = pulls[info.id]?.summary(at: date)
            info.boardProgress = taskStations[info.id]
            info.planSteps = steps[info.id] ?? []
            return info
        }
        updateColumnHeaders(infos: infos, blockedWaits: blockedWaits, now: now)
        let profileInfos = workspaceStore.navigableProfiles.map { profile in
            let profileWorkspaces = workspaces.filter { $0.profileID == profile.id }
            return ProfileInfo(
                id: profile.id,
                name: profile.name,
                colorHex: profile.colorHex,
                isActive: profile.id == activeProfileID,
                workspaceCount: profileWorkspaces.count,
                taskCount: profileWorkspaces.filter { !$0.isInactive }.count,
                // The space on screen: what its cards say. Another one: the
                // same rule, read off its columns.
                attention: profile.id == activeProfileID
                    ? infos.compactMap(\.attention).max()
                    : profileWorkspaces.compactMap {
                        Self.attention(of: $0, blockedWaits: blockedWaits, missionQuestions: missionQuestions, isAsking: askQuestions[$0.id] != nil)
                    }.max(),
                weekTokens: usageMonitor?.report?.week.spaces[profile.id]?.weightedTokens
            )
        }
        sidebar.productWarnings = SidebarPullWarnings.rows(productPulls[activeProfileID]?.tasks ?? [], infos: infos, at: date)
        sidebar.catchUp = sidebarCatchUp(infos: infos)
        sidebar.navigation = sidebarNavigation
        sidebar.showPlan(reading, inSpace: activeProfileID)
        // The sidebar includes the wait on screen. Only ⌘J and its inbox skip it.
        let requested = Self.requestedAgents(in: waitingQueue(snapshot: snapshot, now: now), onScreen: nil)
        let requests = waitingRequests(requested, approvalHolds: approvalHolds, foregroundProcesses: foregroundProcesses)
        let asked = askRequests
        requestsState.requests = requests.filter { $0.columnID != columnOnScreen?.id } + asked
        sidebar.header.show(requests + asked)
        sidebar.update(profiles: profileInfos, workspaces: infos)
        showSquadArrival()
        updateCommandBar(task: infos.first { $0.index == activeWSIndex }, waitingCount: requestsState.requests.count)
        refreshRequestPanels()
        // A rename or a repository added changes what an empty space says.
        refreshEmptySpaceView()
        updateSidebarAttention(infos: infos, missionQuestions: missionQuestions, foregroundProcesses: foregroundProcesses, snapshot: snapshot)
        closeStaleTurnReply()
        if invalidatedSessionBinding { saveState(snapshot: snapshot) }
        drawProjectBoards(stages, now: now)
    }

    /// A running pass ends once the process that sent its event exited (a
    /// Ctrl-Z leaves it there), it named none, or its column closed. An
    /// empty process table says nothing.
    private func followReviewPasses(snapshot: ProcessSnapshot) {
        for workspace in workspaces where !workspace.reviewsRunning.isEmpty {
            workspace.followReviewPasses { running in
                guard workspace.columns.contains(where: { $0.id == running.column }) else { return false }
                guard !snapshot.isEmpty else { return true }
                return running.emitter.map(snapshot.contains) ?? false
            }
        }
    }

    /// A column's facts for its task's row, its agent's status for this
    /// pass given: the sidebar reads it ticking the status machine, the
    /// Board the last tick's. Reads only: what the user saw is the
    /// sidebar's to note.
    func sidebarColumnInfo(
        _ col: ColumnState, at colIndex: Int, in workspace: WorkspaceState, isUserFocused: Bool, agentStatus: AgentStatus,
        foregroundProcess: ForegroundProcess?, approvalHold: PermissionApprovalHold?, missionQuestion: SidebarMissionQuestion?,
        showsDialog: Bool, snapshot: ProcessSnapshot, now: TimeInterval, waitingMessages: SidebarWaitingMessages? = nil
    ) -> ColumnInfo {
        let editorFile = col.editorColumn?.currentPath.map {
            ($0 as NSString).lastPathComponent
        }
        let permissionApproval = sidebarApproval(for: col, hold: approvalHold)
        // The Project Board's rule: an approved dialog stays listed
        // while its tool runs, the column working. A question
        // waits even while subagents work, as the header and ⌘J
        // say; behind a dialog, the dialog is what waits.
        let activity = col.pty?.taskActivity(foreground: foregroundProcess, status: agentStatus)
        let agentProcess = col.shownProcess(inFront: foregroundProcess, snapshot: snapshot)
        let goesOn = activity.flatMap { col.pty?.goesOn(foreground: agentProcess, main: $0) } == true
        let agentStatus = goesOn ? .working : activity?.status ?? agentStatus
        let dialog = agentStatus == .working ? nil : col.pty?.agentVisibleDialog(foreground: agentProcess)
        let asked = dialog == nil ? col.pty?.agentQuestion(foreground: agentProcess) : nil
        return ColumnInfo(
            index: colIndex,
            processName: agentProcess?.name,
            agentLabel: col.taskAgentSelection(foreground: agentProcess)?.label,
            abbreviatedCwd: col.pty?.childCwd?.abbreviatedPath(),
            isFocused: isUserFocused,
            isWebView: col.isWebView,
            webTitle: col.webViewColumn?.pageTitle,
            terminalTitle: col.terminalTitle,
            agentStatus: agentStatus,
            isEditor: col.isEditor,
            editorFileName: editorFile,
            isProjectBoard: col.isProjectBoard,
            isBranchReview: col.isBranchReview,
            editorIsDirty: col.editorColumn?.isDirty ?? false,
            agentElapsedSeconds: col.pty?.agentTurnStartedAt
                .map { Date().timeIntervalSince($0) },
            attentionReason: agentStatus == .needsAttention ? col.pty?.agentAttentionReason : nil,
            permissionApproval: permissionApproval,
            openDialog: activity?.codexChoice ?? dialog?.reason ?? asked.map { .askedInReply($0.text) }
                ?? col.pty?.agentTrustPrompt(foreground: foregroundProcess).map { _ in AgentTrustPrompt.reason },
            stuck: sidebarStuckState(of: col, foregroundProcess: foregroundProcess, snapshot: snapshot, now: now),
            deferredAgent: sidebarDeferredAgent(of: col, in: workspace),
            missionQuestion: missionQuestion,
            circling: circlingHintEnabled ? col.pty?.agentCirclingHint : nil,
            quietFor: col.pty?.agentQuietFor?.shortDuration,
            cutTurnHold: col.pty?.agentTurnFailure?.holdText,
            wentOn: col.pty?.wentOnAfter?.wentOnText,
            turnQuestion: Self.sidebarTurnQuestion(of: col, status: agentStatus, foreground: foregroundProcess),
            questionAskedAt: asked?.since,
            dialog: showsDialog ? dialog?.dialog : nil,
            waitingMessages: waitingMessages,
            id: col.id,
            agents: activity.map { sidebarAgents(of: col, in: workspace, foreground: agentProcess, main: $0) } ?? [],
            isInSquad: workspace.isInSquad(col)
        )
    }

    /// How a task's work ended, for the sidebar's Finished: the digest's closable task (`DailyPass.finish`), quiet
    /// for a day (a turn, a commit not pushed, a check run, the merge), holding no tell and asking the Lead nothing.
    /// Until its pull request and its commits are read (a launch, a new head), the last verdict holds
    /// (`WorkspaceState.lastFinish`). `leads`: each Lead's space, by its id.
    func finish(of workspace: WorkspaceState, missions: [Mission], leads: [String: String], now: TimeInterval) -> DailyPass.Finish? {
        guard !workspace.isLead, !workspace.isResident, !workspace.isInactive, !workspace.isClosing else { return nil }
        let resultAt = DailyPass.resultAt(missions)
        // Read for a task quiet for a day since its last turn whose result was sent.
        let isQuietSinceItsTurn = workspace.lastActivityAt.map { now - $0 >= DailyPass.unattendedAfter } ?? true
        let commits = Self.countsCommits(workspace) && resultAt != nil && isQuietSinceItsTurn
            ? workspace.gitContext?.identity.head.map { UnpushedCommits.Read(head: $0, pullRequestReadAt: workspace.pullRequestReadAt) }
            : nil
        if let commits, workspace.unpushed.asked != commits { readUnpushedCommits(of: workspace, at: commits) }
        let isRead = (workspace.isFolderTask || workspace.pullRequestReadAt != nil) && (commits == nil || workspace.unpushed.landed == commits)
        let task = DailyPass.TaskActivity(
            id: workspace.id, title: workspace.title, isFolderTask: workspace.isFolderTask, pullRequest: workspace.prInfo,
            pullRequestReadAt: workspace.pullRequestReadAt, lastTurnAt: workspace.lastActivityAt,
            lastCommitAt: commits == nil ? nil : workspace.unpushed.newest, resultAt: resultAt, keptInTasksAt: workspace.keptInTasksAt,
            mergedAt: workspace.pullRequestReadAt == nil ? workspace.lastMergedAt : nil
        )
        let outcome = isRead ? DailyPass.finish(of: task, now: now) : workspace.lastFinish
        let finish = outcome != nil && isQuiet(workspace, task, missions: missions, leads: leads, now: now) ? outcome : nil
        if isRead, workspace.lastFinish != finish { workspace.lastFinish = finish }
        return finish
    }

    /// Commits not pushed count for a task with no pull request, or not read yet whose last verdict was its result:
    /// a merged or closed one's are on GitHub.
    static func countsCommits(_ workspace: WorkspaceState) -> Bool {
        guard workspace.pullRequestReadAt == nil else { return workspace.prInfo == nil }
        if case .resultSent? = workspace.lastFinish { return true }
        return false
    }

    private func isQuiet(
        _ workspace: WorkspaceState, _ task: DailyPass.TaskActivity, missions: [Mission], leads: [String: String], now: TimeInterval
    ) -> Bool {
        // The daily pass's tasks: its space's Lead's two-way Missions', or a task's folder (`isTask`, read last).
        let isLeads = missions.contains { mission in leads[mission.parentWorkspaceID] == workspace.profileID && mission.oneWay != true }
        let asksTheLead = missions.contains {
            MissionStore.shared.waitingQuestion(childWorkspaceID: workspace.id, childAgentUUID: $0.childAgentUUID) != nil
        }
        // No activity read yet is no quiet task.
        guard let last = task.lastActivity else { return false }
        return now - last.time >= DailyPass.unattendedAfter && workspace.mergeWaits.isEmpty && !asksTheLead
            && (isLeads || Self.isTask(workspace))
    }

    /// Reads, off the main thread, what `workspace`'s branch holds that no remote has; the last count stays until then.
    private func readUnpushedCommits(of workspace: WorkspaceState, at read: UnpushedCommits.Read) {
        workspace.unpushed.asked = read
        let folder = workspace.cwd
        DispatchQueue.global(qos: .utility).async {
            let commits = GitDetect.unpushedCommits(at: folder)
            DispatchQueue.main.async { @MainActor [weak self, weak workspace] in
                guard let workspace, workspace.unpushed.asked == read else { return }
                // One that fails says nothing.
                workspace.unpushed = UnpushedCommits(count: commits?.count ?? 0, newest: commits?.newest, landed: read, asked: read)
                self?.scheduleMetadataRefresh()
            }
        }
    }

    /// A task's row, from its columns' facts.
    func sidebarWorkspaceInfo(
        at index: Int, columns: [ColumnInfo], isActive: Bool, parentTitle: String?, snapshot: ProcessSnapshot
    ) -> WorkspaceInfo {
        let workspace = workspaces[index]
        // The Board reads the status line: there too, the cloud says where the task is.
        let cloud = cloudLine(workspace) ?? cloudAnswerWait(workspace, snapshot: snapshot) ?? cloudCopyLine(workspace)
        if let wait = workspace.waitingStart, let start = wait.pendingStart, let state = wait.waitingState {
            workspace.columns.first?.waitingTask?.configure(.init(state: state, repository: start.repository, description: start.description))
        }
        var info = WorkspaceInfo(id: workspace.id, index: index, title: workspace.title,
                      profileID: workspace.profileID, isInactive: workspace.isInactive,
                      columnCount: workspace.columns.count,
                      focusedColumn: workspace.focusedIndex,
                      gitBranch: workspace.gitBranch, notification: workspace.notification, isActive: isActive,
                      columns: columns, prInfo: workspace.pullInSpace, prFeedback: workspace.prFeedback?.counts,
                      ciFlakyReason: workspace.ciFlakyReason,
                      diffStats: workspace.diffStats,
                      purpose: workspace.purpose, nextStep: workspace.nextStep,
                      blocker: workspace.blocker, phase: workspace.effectivePhase,
                      // A status line written before the option went off is no summary.
                      lastSummary: turnStatusEnabled || !workspace.lastSummaryIsStatus ? workspace.lastSummary : nil,
                      lastActivityAt: workspace.lastActivityAt,
                      reviewBadges: workspace.reviewBadges,
                      boardProgress: taskStations[workspace.id],
                      mergedCleanup: mergedCleanupOffer(workspaceIndex: index),
                      isLead: workspace.isLead,
                      parentTitle: parentTitle,
                      statusLine: turnStatusEnabled || workspace.squad != nil ? workspace.statusLine : nil,
                      turnStatusLine: turnStatusEnabled ? workspace.turnStatusLine : nil,
                      leadReview: workspace.isLead ? leadReview(inSpace: workspace.profileID) : LeadReview(),
                      dailyPassNote: workspace.isLead ? dailyPassNote(inSpace: workspace.profileID) : nil,
                      followUp: followUpRow(of: workspace),
                      heldMessages: SidebarHeldMessages(workspace.mergeWaits), waitingTask: workspace.waitingStart?.waitingState)
        info.usage = taskUsage(of: workspace)
        info.isResident = workspace.isResident
        info.wordsWait = workspace.isLead && !workspace.wordsToGive.isEmpty
        info.character = workspace.character
        info.leadsAgents = workspace.isLead
            && workspaces.contains { $0.isResident && !$0.isInactive && $0.profileID == workspace.profileID }
        let now = Date().timeIntervalSince1970
        // A turn the quit cut, held as a wake is, says so before its next wake.
        let heldGoOn = heldGoOn(of: workspace, now: now).map { hold in
            SidebarWake(state: .held(hold), line: AgentWake(at: now, reason: RelaunchResume.continueText).line(.held(hold), when: ""))
        }
        info.kept = keptFact(of: workspace, now: now)
        info.setupChange = setupChange(of: workspace, now: now)
        info.awaitedChecks = awaitedChecks(in: workspace, snapshot: snapshot, now: now).values.min()
        info.hasOwnWake = workspace.wake != nil
        info.watch = workspace.watch?.watchLine
        info.wake = heldGoOn ?? workspace.nextWake.map { wake in
            let state = wakeState(wake, of: workspace, now: now, snapshot: snapshot)
            let when = state == .next ? wake.when(now: now, timeZone: .current, locale: .current) : nil
            return SidebarWake(state: state, line: wake.line(state, when: when ?? "", other: wake.talk.map(otherAgent) ?? ""), when: when, at: wake.at)
        }
        info.talk = workspace.asking.map { talkRow($0, of: workspace, now: now, snapshot: snapshot) }
        info.allowedAsks = workspace.isResident ? allowed(by: workspace).map { SidebarAllowedAsk(id: $0.id, name: Self.bannerName(of: $0)) } : []
        info.last = workspace.last.map { last in
            SidebarLast(line: last.line(now: now, timeZone: .current, locale: .current), words: last.words, isNew: last.state == .unread)
        }
        info.cloud = cloud ?? (info.agentStep == nil ? cloudAsideLine(workspace) : nil)
        info.statusLine = info.cloud?.text ?? info.statusLine
        info.frontPill = workspace.frontPill
        info.shipping = workspace.prInfo.flatMap { pullRequest in
            pullRequest.state == .merged
                ? changelogStore?.shipping(ofPullRequestAt: pullRequest.url, installedBuild: sideEffects.installedBuild()) : nil
        }
        return info
    }

    /// Every column's foreground process, shown or not, and what follows
    /// from it before statuses are read: session bindings of a replaced
    /// agent, stuck agents (the one in another space is the one nobody
    /// watches). True when a binding changed and state must be saved.
    private func followForegroundProcesses(
        snapshot: ProcessSnapshot,
        now: TimeInterval
    ) -> ([ObjectIdentifier: ForegroundProcess], Bool) {
        var foregroundProcesses: [ObjectIdentifier: ForegroundProcess] = [:]
        var invalidatedSessionBinding = false
        for workspace in workspaces {
            for column in workspace.columns {
                let foregroundProcess = column.pty?.foregroundProcess(snapshot: snapshot)
                if let foregroundProcess {
                    foregroundProcesses[ObjectIdentifier(column)] = foregroundProcess
                }
                if column.invalidateAgentSessionsIfProcessChanged(
                    foregroundProcess: foregroundProcess
                ) {
                    invalidatedSessionBinding = true
                }
                // A task's new folder is where an agent asks for trust; agy
                // trusts exact paths, so a new worktree asks again.
                if workspace.isFolderTask || foregroundProcess?.agent?.folderTrust == .everyFolder {
                    watchTrustPrompt(of: column, foreground: foregroundProcess, now: now)
                }
                refreshStuckAgent(
                    column, in: workspace,
                    foregroundProcess: foregroundProcess, snapshot: snapshot, now: now
                )
            }
        }
        closeEndedAgentSessions(now: now)
        return (foregroundProcesses, invalidatedSessionBinding)
    }

    /// The terminal headers show their agent as the sidebar reads it, and
    /// what blocks it on the user as ⌘J does.
    private func updateColumnHeaders(
        infos: [WorkspaceInfo], blockedWaits: [ObjectIdentifier: AgentWait], now: TimeInterval
    ) {
        var returns: [UUID: ColumnState.SquadReturn] = [:]
        for info in infos {
            for member in info.squad?.members ?? [] {
                returns[member.columnID] = .init(thread: info.title, member: member.name, needsReconnect: member.needsReconnect)
            }
        }
        for info in infos {
            guard let workspace = workspaces[safe: info.index] else { continue }
            for column in info.columns {
                guard let state = workspace.columns[safe: column.index], state.pty != nil else { continue }
                state.showSquadReturn(returns[state.id], target: self)
                state.updateHeaderAgentState(column, wait: blockedWaits[ObjectIdentifier(state)], now: now, station: info.station)
            }
        }
    }

    /// Reads the screen of an agent that may be asking whether to trust its
    /// folder (see AgentTrustPrompt).
    private func watchTrustPrompt(of column: ColumnState, foreground: ForegroundProcess?, now: TimeInterval) {
        guard let pty = column.pty, let foreground, pty.beginTrustPromptRead(foreground: foreground, now: now) else { return }
        pty.readTrustPrompt { [weak pty] shown in
            pty?.finishTrustPromptRead(shown: shown, foreground: foreground, now: Date().timeIntervalSince1970)
        }
    }

    /// The other spaces' columns tick too, unfocused: the space dots, the
    /// Dock badge and keep-awake read their status, which would otherwise
    /// stay frozen from when the space was last on screen — an agent
    /// without hooks "working" long after it went quiet.
    private func tickHiddenSpaceAgents(
        visibleIndices: [Int],
        foregroundProcesses: [ObjectIdentifier: ForegroundProcess],
        processTableRead: Bool,
        snapshot: ProcessSnapshot
    ) {
        let visible = Set(visibleIndices)
        for (index, workspace) in workspaces.enumerated() where !visible.contains(index) {
            for column in workspace.columns {
                let foregroundProcess = foregroundProcesses[ObjectIdentifier(column)]
                _ = column.pty?.agentStatus(
                    foregroundProcess: foregroundProcess,
                    isUserFocused: false,
                    processTableRead: processTableRead,
                    claudeFiredHooks: foregroundProcess.map { column.claudeHooksFired(inFront: $0, snapshot: snapshot) } ?? false
                )
            }
        }
    }

    /// `WorkspaceInfo.attention` for a workspace of another space, which
    /// has no card: what blocks its agents (`blockedWaits`: a dialog on
    /// screen, a failed turn, an exit mid-turn), their attention, and what
    /// happened while the user was away.
    private static func attention(
        of workspace: WorkspaceState,
        blockedWaits: [ObjectIdentifier: AgentWait],
        missionQuestions: [ObjectIdentifier: SidebarMissionQuestion],
        isAsking: Bool
    ) -> AttentionSignal? {
        var signals: [AttentionSignal] = isAsking ? [.waiting] : []
        for column in workspace.columns {
            if missionQuestions[ObjectIdentifier(column)]?.handOff != nil { signals.append(.waiting) }
            guard let pty = column.pty else { continue }
            let status = pty.cachedAgentState
            if let wait = blockedWaits[ObjectIdentifier(column)], wait.blocks(whileStatus: status) {
                signals.append(wait.reason.signal)
            }
            if status == .needsAttention, !workspace.isBetweenSquadTurns(column) { signals.append(AttentionSignal.of(pty.agentAttentionReason)) }
        }
        if let notification = workspace.notification { signals.append(notification) }
        // A kept agent's first question to another waits for the user's Allow on its card.
        if workspace.asking?.waitsForUser == true { signals.append(.waiting) }
        return signals.max()
    }

    private func updateSidebarAttention(
        infos: [WorkspaceInfo], missionQuestions: [ObjectIdentifier: SidebarMissionQuestion],
        foregroundProcesses: [ObjectIdentifier: ForegroundProcess], snapshot: ProcessSnapshot
    ) {
        let askQuestions = askQuestions
        // Dock badge: workspaces currently waiting for attention, an agent
        // asking to trust its folder too (no hook says it waits).
        let attentionCount = workspaces.filter { workspace in
            workspace.hasNotification || askQuestions[workspace.id] != nil
                || workspace.columns.contains { column in
                    Self.countsInDockBadge(
                        agentState: column.pty?.cachedAgentState, reason: column.pty?.agentAttentionReason,
                        isQuietTurnEnd: column.pty?.isQuietTurnEnd ?? false || workspace.isBetweenSquadTurns(column),
                        missionQuestion: missionQuestions[ObjectIdentifier(column)]
                    ) || column.pty?.agentTrustPrompt(foreground: foregroundProcesses[ObjectIdentifier(column)]) != nil
                }
        }.count
        NiruxNotifier.shared.updateDockBadge(attentionCount: attentionCount)
        // Same source, the other way: agents still working.
        updateKeepAwake(snapshot: snapshot)
        titleBarReadout?.update(running: agentsRunning)

        if let workspace = activeWorkspace,
           let wsInfo = infos.first(where: { $0.index == activeWSIndex }) {
            columnIndicator.update(
                columnCount: workspace.rowCount, focusedIndex: workspace.focusedIndex < workspace.rowCount ? workspace.focusedIndex : workspace.frontReturnIndex,
                columnSignals: wsInfo.columns.prefix(workspace.rowCount).map(\.offScreenAttention)
            )
        } else {
            // An empty space: no columns to point at.
            columnIndicator.update(columnCount: 0, focusedIndex: 0)
        }

        // Each column's light, and the viewport's edges for the agents out
        // of view.
        updateAgentLights(infos: infos)
    }

    /// Whether a column counts in the Dock badge: its agent waits on the
    /// user. Not a Claude turn end that hasn't alerted (its verdict is on
    /// its way, or it found the turn done), nor a Mission child that ended
    /// its turn to wait on its parent.
    static func countsInDockBadge(
        agentState: AgentStatus?,
        reason: AgentAttentionReason?,
        isQuietTurnEnd: Bool,
        missionQuestion: SidebarMissionQuestion?
    ) -> Bool {
        if missionQuestion?.handOff != nil { return true }
        guard agentState == .needsAttention, !isQuietTurnEnd else { return false }
        return reason.map { missionQuestion?.silences($0) == true } != true
    }

    func clearAllAgentAttention() {
        // Called from `didBecomeActiveNotification`. Must stay cheap — the
        // full `updateSidebar()` does a `sysctl(KERN_PROC_ALL)` plus a
        // `proc_pidinfo` per column, and on resume that can land in the same
        // tick as Metal restoring every Ghostty surface, freezing the UI for
        // seconds when many agents are running. Just clear the flags and the
        // lights of what waited; the next heartbeat (2s) refreshes the
        // sidebar with fresh process info.
        NiruxNotifier.shared.updateDockBadge(attentionCount: 0)
        NiruxNotifier.shared.clearDelivered()
        for workspace in workspaces {
            workspace.notification = nil
            for col in workspace.columns { col.pty?.clearAgentAttention() }
        }
        clearAgentAlertLights()
    }

    private static let flashOverlayID = NSUserInterfaceItemIdentifier("nirux.focusFlashOverlay")

    /// One-shot border pulse on a column — click feedback for notification
    /// click-through, which is otherwise a visual no-op when the target is
    /// already focused. Runs as an overlay so it can't
    /// clobber the focus border or the attention pulse. The overlay's model
    /// opacity is 0: if the animation never runs or is dropped (layer
    /// rebuilt, view detached mid-flash), the failure mode is an invisible
    /// view, never a stuck border — and a delayed backstop removes it even
    /// if the CATransaction completion is lost.
    func flashColumnBorder(workspaceIndex: Int, columnIndex: Int?) {
        guard let workspace = workspaces[safe: workspaceIndex] else { return }
        let colIndex = columnIndex.flatMap { workspace.columns.indices.contains($0) ? $0 : nil }
            ?? workspace.focusedIndex
        guard let col = workspace.columns[safe: colIndex] else { return }

        // A notification storm can flash the same column repeatedly —
        // never stack overlays.
        col.view.subviews.filter { $0.identifier == Self.flashOverlayID }
            .forEach { $0.removeFromSuperview() }

        let overlay = SidebarBackgroundView(frame: col.view.bounds)
        overlay.identifier = Self.flashOverlayID
        overlay.autoresizingMask = [.width, .height]
        overlay.wantsLayer = true
        // The column's own corners, so that its clip leaves the ring whole.
        overlay.layer?.cornerRadius = Theme.Radius.column
        overlay.layer?.borderWidth = 3
        overlay.layer?.borderColor = Theme.Color.accent.cgColor
        overlay.layer?.opacity = 0
        col.view.addSubview(overlay)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak overlay] in
            overlay?.removeFromSuperview()
        }
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1.0
        blink.toValue = 0.0
        blink.duration = 0.3
        blink.repeatCount = 2
        overlay.layer?.add(blink, forKey: "focusFlash")
        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak overlay] in
            overlay?.removeFromSuperview()
        }
    }

    func applyAgentHookEvents(_ events: [AgentHookCenter.AppliedEvent]) {
        let snapshot = ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        var changed = false
        for appliedEvent in events {
            let event = appliedEvent.event
            if appliedEvent.restoreChanged { changed = true }
            if event.kind == .agy {
                let column = appliedEvent.resolution.column
                if event.name != .postToolUse, column.captureAgySession(
                    sessionID: event.sessionID,
                    rootSessionID: event.rootSessionID,
                    at: event.timestamp,
                    eventName: event.name,
                    emitterProcess: event.emitterProcess,
                    snapshot: snapshot
                ) {
                    // A switch and a return can both arrive before the next heartbeat.
                    let space = appliedEvent.resolution.workspace.profileID
                    let shares = cloudJournalCenter.leads
                    if let prior = shares.active[space]?.destination ?? shares.pending[space]?.destination,
                       prior.workspace == appliedEvent.resolution.workspace.id, prior.worker == appliedEvent.resolution.column.agentUUID,
                       appliedEvent.resolution.column.boundAgySessionID(of: prior.process) != prior.session {
                        pauseLeadShare(in: space)
                    }
                    changed = true
                }
                // `/new` leaves the last conversation's agents at work out of sight.
                if let pty = column.pty, let agy = pty.foregroundProcess(snapshot: snapshot)?.instance, agy == event.emitterProcess,
                   [nil, event.rootSessionID ?? event.sessionID].contains(column.boundAgySessionID(of: agy)) {
                    pty.noteAgents(of: event)
                }
                continue
            }
            if event.kind == .codex,
               endCodexWake(event, in: appliedEvent.resolution.column, of: appliedEvent.resolution.workspace, snapshot: snapshot) {
                changed = true
            }
            takeQuotaReceipt(appliedEvent, snapshot: snapshot)
            recordAgentSession(appliedEvent, snapshot: snapshot)
            if let entry = LoopLog.entry(of: event) {
                LoopLog.lines.appendInBackground(entry, spaceID: appliedEvent.resolution.workspace.profileID)
            }

            if appliedEvent.resolution.workspace.recordAgentHookActivity(event) {
                changed = true
            }
            // In the drain's order: a pass, then its turn's end, ends it.
            appliedEvent.resolution.workspace.noteReviewPasses(of: event, in: appliedEvent.resolution.column.id, now: now)
            if let commit = event.reviewedCommit, appliedEvent.resolution.workspace.recordReviewPasses(
                event.passes, head: commit.head, branch: commit.branch, at: event.timestamp, fork: event.name == .subagentStart ? event.agentID : nil
            ) { changed = true }
            if appliedEvent.resolution.workspace.followReviewers(event) { changed = true }
        }
        settleHookClaims(after: events.map(\.event))
        updateSidebar(snapshot: snapshot)
        if changed { saveState(snapshot: snapshot) }
        // What a hook says in the background goes on the server at once.
        followCloudJournalsAway(soon: true)
        // After this drain: a turn that ended may have freed a Mission
        // agent's prompt for a message waiting to be typed, or a wake.
        // Codex's turn end too: it may prove the thread its OSC `done` came before.
        if events.contains(where: { $0.event.kind.statusSource == .hooks && [.stop, .stopFailure, .turnComplete].contains($0.event.name) }) {
            DispatchQueue.main.async { [weak self] in
                self?.typeMissionMessages()
                self?.checkAgentWakes()
            }
        }
    }

    /// A turn's status line landed on its task: its row says it, and the
    /// state file keeps it.
    func turnStatusChanged() {
        updateSidebar()
        saveState()
    }

    /// The status lines on or off on the rows at once. Back on, the lines
    /// written before are forgotten: turns ended meanwhile without one.
    func setTurnStatus(enabled: Bool) {
        turnStatusEnabled = enabled
        if enabled {
            for workspace in workspaces where workspace.lastSummaryIsStatus { workspace.lastSummaryIsStatus = false }
            saveState()
        }
        updateSidebar()
    }

    /// MissionEventCenter delivery target, once per event (the ledger then
    /// marks it delivered). The event itself waits in the ledger to be
    /// typed into its recipient's prompt; the child's card shows a waiting
    /// question from the ledger too (`missionQuestion(for:)`).
    func handleMissionEvent(_ mission: Mission, event: MissionEvent) -> Bool {
        missionWaits.checkedAt = nil
        let workspace = workspaces.first(where: { $0.id == mission.childWorkspaceID })
        switch event.kind {
        case .acknowledged, .didNotStart:
            return false
        case .response:
            // Answered: the question handed to the user is over.
            if workspace?.notification == .waiting { workspace?.notification = nil }
        case .completed:
            // So are its open questions.
            if workspace?.notification == .waiting { workspace?.notification = nil }
            NiruxNotifier.shared.postMissionEvent(
                workspaceID: mission.childWorkspaceID,
                workspaceTitle: workspace?.title ?? mission.branch,
                columnIndex: workspace?.columns.firstIndex(where: { $0.agentUUID == mission.childAgentUUID }),
                kind: event.kind,
                message: event.message
            )
        case .instruction:
            // A `tell` from the CLI: the conversation it is for.
            if event.childSessionID == nil { noteConversation(of: mission, forInstruction: event.id) }
        case .question:
            break
        }
        resumeRestingRecipient(of: MissionStore.AcceptedEvent(mission: mission, event: event))
        updateSidebar()
        // Once the event is marked delivered: its recipient's prompt may be
        // free now.
        DispatchQueue.main.async { [weak self] in self?.typeMissionMessages() }
        return true
    }

    // MARK: - Metadata Refresh

    func wireMetadataAndGitRefresh(_ workspace: WorkspaceState) {
        workspace.onMetadataChanged = { [weak self] in self?.scheduleMetadataRefresh() }
        wireThread(workspace)
        workspace.onProgramTurnOver = { [weak self, weak workspace] in
            // At once: the next turn can come in the same read of the terminal.
            if let workspace {
                self?.journalAgyTurnEnd(in: workspace)
                self?.settleHanded(in: workspace)
                self?.endAgyWakes(in: workspace)
            }
            DispatchQueue.main.async { [weak self, weak workspace] in
                self?.typeMissionMessages()
                if workspace?.isResident == true { self?.checkAgentWakes() }
            }
        }
        // The header follows its title immediately (no "· path" flicker);
        // the snapshot is only taken for shell titles such as "zsh".
        workspace.onColumnTitleChanged = { [weak self] column in
            column.updateHeaderTitle(snapshot: self?.noteShown(ProcessSnapshot()) ?? ProcessSnapshot())
        }
        workspace.onFocusedColumnChanged = { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            self.quickSwitch.focusMoved()
            self.refreshGitContextNow(for: workspace)
        }
        workspace.onColumnsLaidOut = { [weak self, weak workspace] in
            guard let self, let workspace, workspace === self.activeWorkspace else { return }
            self.refreshSidebarNavigation()
        }
        workspace.onGitContextChanged = { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            self.gitRefresh.gitContextChanged(workspace)
            self.scheduleMetadataRefresh()
            self.refreshPRInfo(for: [workspace])
        }
    }

    /// Minimum spacing between metadata-driven refreshes. A spinning agent
    /// title fires many times per second per column; each refresh walks the
    /// whole process table.
    static let metadataRefreshInterval: TimeInterval = 0.25

    /// Coalesce sidebar/header refreshes: the first request after a quiet
    /// period runs on the next main-queue turn, later ones within the window
    /// collapse into one trailing refresh.
    func scheduleMetadataRefresh() {
        metadataRequestedAt = ProcessInfo.processInfo.systemUptime
        guard !isMetadataRefreshScheduled else { return }
        isMetadataRefreshScheduled = true
        let delay = max(
            0,
            lastMetadataRefreshAt + Self.metadataRefreshInterval - ProcessInfo.processInfo.systemUptime
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // The heartbeat may have refreshed in the meantime.
            guard let self, self.isMetadataRefreshScheduled, !self.isMetadataSnapshotInFlight else { return }
            self.isMetadataSnapshotInFlight = true
            let read = self.readsProcesses
            Self.processSnapshotQueue.async { [weak self] in
                let snapshot = read()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.isMetadataSnapshotInFlight = false
                        guard self.isMetadataRefreshScheduled else { return }
                        self.refreshMetadata(snapshot: self.newest(snapshot))
                    }
                }
            }
        }
    }

    /// `reading`, from the background, unless the screen shows a table read
    /// after it began, or a refresh was asked since: then one taken now.
    func newest(_ reading: ProcessSnapshot) -> ProcessSnapshot {
        reading.takenAt >= max(shownReadingAt, metadataRequestedAt) ? reading : ProcessSnapshot()
    }

    @discardableResult
    func noteShown(_ reading: ProcessSnapshot) -> ProcessSnapshot {
        shownReadingAt = max(shownReadingAt, reading.readAt)
        return reading
    }

    /// Codex tells its agents in its files only, read off the main thread.
    func readCodexAgents(snapshot: ProcessSnapshot) {
        for pty in workspaces.flatMap(\.columns).compactMap(\.pty) {
            guard let codex = pty.foregroundProcess(snapshot: snapshot), codex.interactiveAgent == .codex,
                  let held = pty.beginCodexAgentsRead(of: codex.instance) else { continue }
            let rollouts = Set(Self.rollouts(heldBy: codex.instance, in: snapshot))
            Task { [weak self, weak pty] in
                let read = await Task.detached(priority: .utility) { held.reading(rollouts, at: Date().timeIntervalSince1970) }.value
                if pty?.noteCodexAgents(read) == true { self?.scheduleMetadataRefresh() }
            }
        }
    }

    /// One process-table scan shared by the headers and the sidebar.
    func refreshMetadata(snapshot: ProcessSnapshot? = nil) {
        isMetadataRefreshScheduled = false
        lastMetadataRefreshAt = ProcessInfo.processInfo.systemUptime
        // A column that came on screen without a relayout (a dragged
        // width) resumes from here at the latest.
        scheduleDeferredAgentsOnScreen(restartingWait: false)
        // A window that came back in view (occlusion, the app's return).
        refreshStaleBranchReviewsOnScreen()
        let snapshot = snapshot ?? ProcessSnapshot()
        writeHooksForAgentTypedByHand(snapshot: snapshot)
        reviewSendPanel?.onRefresh?(snapshot)
        (window?.attachedSheet as? MergeQueueJournalPanel)?.refreshResolution(snapshot: snapshot)
        for workspace in workspaces { for column in workspace.columns { column.pty?.settlePromptWatchers(snapshot: snapshot) } }
        noticeInstalledAgent(snapshot: snapshot)
        refreshHeaderTitles(snapshot: snapshot)
        updateSidebar(snapshot: snapshot)
        readCodexAgents(snapshot: snapshot)
    }

    // MARK: - Git & PR Refresh

    /// The workspace on screen is followed closely even when archived (its
    /// PR still is not: PRDetect.shouldRefresh keeps archived ones offline),
    /// and an archived one a merge wait follows as any other (`awaited`).
    func gitRefreshTier(for workspace: WorkspaceState, awaited: Set<String>? = nil) -> GitRefreshTier {
        if workspace === activeWorkspace { return .focused }
        if workspace.isInactive, !(awaited ?? awaitedWorkspaceIDs).contains(workspace.id) { return .archived }
        return .background
    }

    var gitRefreshTiers: [(workspace: WorkspaceState, tier: GitRefreshTier)] {
        let awaited = awaitedWorkspaceIDs
        return workspaces.filter { !$0.isWaitingTask && !$0.isThreadOnly }.map { ($0, gitRefreshTier(for: $0, awaited: awaited)) }
    }

    func refreshGitAndPullRequests() {
        let tiers = gitRefreshTiers
        gitRefresh.tick(tiers)
        refreshPRInfo(for: gitRefresh.pullRequestsDue(tiers, awaited: awaitedWorkspaceIDs))
        // After the PR pass, which recomputes diff stats for what it touched.
        refreshDiffStats(for: gitRefresh.diffStatsDue(tiers))
    }

    /// Focus, a focused-column switch or an unarchive: read now instead of
    /// waiting for the throttles.
    func refreshGitContextNow(for workspace: WorkspaceState) {
        guard !workspace.isWaitingTask, !workspace.isThreadOnly else { return }
        gitRefresh.refreshNow(workspace, tier: gitRefreshTier(for: workspace))
    }

    /// App activation: events that arrived while inactive were only
    /// recorded, so bring what is on screen up to date right away.
    func resumeGitRefresh() {
        gitRefresh.isSuspended = false
        for (workspace, tier) in gitRefreshTiers where tier == .focused {
            gitRefresh.refreshNow(workspace, tier: tier)
        }
    }

    func refreshPRInfo(for candidates: [WorkspaceState]) {
        for workspace in candidates {
            guard PRDetect.shouldRefresh(
                isInactive: !followsPullRequest(workspace),
                branch: workspace.gitBranch
            ), let requestedContext = workspace.gitContext else { continue }
            let branch = requestedContext.branch
            let cwd = workspace.focusedWorkingDirectory
            guard let observation = workspace.beginPullRequestObservation(for: requestedContext) else { continue }
            gitRefresh.notePullRequestRefresh(workspace)
            if !workspace.isInactive {
                startDiffStatsRefresh(for: workspace, at: cwd, context: requestedContext, reuseContext: true)
            }
            fetchPullRequest(branch, cwd, workspace.cwd, requestedContext) { [weak self, weak workspace] result in
                guard let workspace else { return }
                guard self?.followsPullRequest(workspace) == true else {
                    workspace.finishPullRequestObservation(observation)
                    return
                }
                guard case .success(let queriedContext, let info) = result,
                      workspace.isCurrentPullRequestObservation(observation, for: queriedContext)
                else {
                    workspace.finishPullRequestObservation(observation)
                    return
                }
                let currentCwd = workspace.focusedWorkingDirectory
                GitDetect.contextAsync(at: currentCwd, startFolder: workspace.cwd) { [weak self, weak workspace] result in
                    guard let workspace else { return }
                    guard self?.followsPullRequest(workspace) == true,
                          case .observed(let currentContext) = result,
                          workspace.isCurrentPullRequestObservation(observation, for: currentContext) else {
                        workspace.finishPullRequestObservation(observation)
                        return
                    }
                    let changed = workspace.applyPullRequestInfo(
                        info,
                        for: queriedContext,
                        observation: observation
                    )
                    self?.followMergeWaits(awaiting: workspace, read: info, now: observation.startedAt)
                    // An archived task is read for the waits on it only.
                    guard !workspace.isInactive else {
                        if changed { self?.scheduleMetadataRefresh() }
                        return
                    }
                    // Even unchanged: the history may have loaded since,
                    // and the first read after launch records what is
                    // already red.
                    self?.noteSessionPullRequest(of: workspace)
                    // Every read of an open PR, changed or not: feedback
                    // moves without the PR's own fields moving.
                    if workspace.prInfo == info { self?.refreshPRFeedback(for: workspace) }
                    self?.reportNewRedChecks(in: workspace)
                    if workspace.prInfo == info {
                        self?.followUpPullRequest(of: workspace)
                    }
                    guard changed else { return }
                    self?.scheduleMetadataRefresh()
                }
            }
        }
    }

    /// `git diff --shortstat` alone, between PR refreshes: the dirty bit
    /// does not move while an agent keeps editing a dirty tree.
    func refreshDiffStats(for candidates: [WorkspaceState]) {
        for workspace in candidates {
            guard PRDetect.shouldRefresh(
                isInactive: workspace.isInactive,
                branch: workspace.gitBranch
            ), let context = workspace.gitContext else { continue }
            startDiffStatsRefresh(for: workspace, at: workspace.focusedWorkingDirectory, context: context)
        }
    }

    private func startDiffStatsRefresh(
        for workspace: WorkspaceState,
        at cwd: String,
        context: GitContext,
        reuseContext: Bool = false
    ) {
        guard let observation = workspace.beginDiffStatsObservation(at: cwd, for: context) else { return }
        // The context's "no tracked change" is as old as the context: that
        // answer isn't a read, so a change since still gets one.
        if reuseContext, !context.identity.hasTrackedDiff {
            if workspace.applyDiffStatsObservation(.observed(context: context, stats: nil), observation: observation) {
                scheduleMetadataRefresh()
            }
            return
        }
        gitRefresh.noteDiffStatsRefresh(workspace)
        PRDetect.diffStatsAsync(
            cwd: cwd,
            startFolder: workspace.cwd,
            knownContext: reuseContext ? context : nil
        ) { [weak self, weak workspace] result in
            guard let workspace else { return }
            self?.gitRefresh.finishDiffStatsRefresh(workspace)
            guard !workspace.isInactive,
                  workspace.applyDiffStatsObservation(result, observation: observation)
            else { return }
            self?.scheduleMetadataRefresh()
        }
    }

    // MARK: - Terminal Redraw

    /// Ctrl+L repaints a TUI in front (vim, htop). Not a shell, nor an
    /// agent: it redraws from SIGWINCH alone, and Ctrl+L clears its
    /// session (Claude Code rebinds it to `/clear`, Gemini CLI clears its
    /// history), so a layout change (⌘E's width cycle) wiped active ones.
    nonisolated static func repaintsWithCtrlL(_ processName: String) -> Bool {
        !Shell.isShell(processName) && CodingAgent(rawValue: processName) == nil
    }

    /// Heavy redraw: refresh every terminal surface, and Ctrl+L to the
    /// programs that need it to repaint their buffer, if they read it now:
    /// in line mode, it would wait for the next reader, the agent a launch
    /// step (a setup script) runs before.
    func redrawAllTerminals() {
        let snap = ProcessSnapshot()
        for workspace in workspaces {
            for col in workspace.columns {
                col.terminalView?.fitToSize()
                col.pty?.forceRedraw()
                col.terminalView?.needsDisplay = true
                if let pty = col.pty, pty.readsKeysAsTyped,
                   let name = pty.foregroundProcessName(snapshot: snap), Self.repaintsWithCtrlL(name) {
                    pty.sendRaw(Data([0x0C]))
                }
            }
        }
    }
}

extension NiruxShellView {
    /// The navigator rows' state: the Board row selected while the space's
    /// Board column shows on screen (`showsColumn`, the one definition of in
    /// view): it opens beside the agent, and a click between the two leaves
    /// both shown. Pressable while a task is open (the Board opens beside
    /// it).
    var sidebarNavigation: SidebarNavigation {
        sidebarNavigation(
            hasBoard: showsBoard(inSpace: activeProfileID), hasKnowledge: showsKnowledge(inSpace: activeProfileID),
            hasHistory: hasSessionHistory(inSpace: activeProfileID)
        )
    }

    private func sidebarNavigation(hasBoard: Bool, hasKnowledge: Bool, hasHistory: Bool) -> SidebarNavigation {
        var navigation = SidebarNavigation(
            productShown: productRegister != nil, knowledgeShown: knowledgeView != nil, waitingBricks: waitingBrickCount(inSpace: activeProfileID),
            boardAvailable: false, hasBoard: hasBoard, hasKnowledge: hasKnowledge, hasHistory: hasHistory
        )
        guard let workspace = activeWorkspace, !workspace.isClosing else { return navigation }
        navigation.boardAvailable = true
        navigation.boardShown = place == nil && workspace.columns.indices.contains { index in
            let column = workspace.columns[index]
            return column.projectBoard != nil && !column.isClosing && workspace.showsColumn(at: index)
        }
        return navigation
    }

    /// The navigator rows follow the columns in view: a Board column
    /// scrolled, resized or moved into or out of view.
    func refreshSidebarNavigation() {
        // Whether Board, Knowledge and History show reads files: it waits for the next update.
        let shown = sidebar.navigation
        let navigation = sidebarNavigation(hasBoard: shown.hasBoard, hasKnowledge: shown.hasKnowledge, hasHistory: shown.hasHistory)
        // Each frame of a resize lays the columns out: most change nothing.
        guard navigation != sidebar.navigation else { return }
        sidebar.navigation = navigation
        // Not inside the layout pass: on the next turn, where nothing is
        // left to do if an update meanwhile rebuilt the rows.
        DispatchQueue.main.async { [weak self] in self?.sidebar.renderIfChanged() }
    }
}
