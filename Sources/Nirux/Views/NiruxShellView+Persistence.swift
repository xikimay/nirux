import AppKit

// MARK: - State Persistence

extension NiruxShellView {
    func restoreState() {
        // What the last run's agents left in the Mission mailbox.
        defer { settleMissionMailbox() }
        defer { endRights() }
        AgyMessageHook.clear()
        defer { restoreProductStarts() }
        // The spaces' logs, whether or not anything ever reads them.
        defer {
            LoopLog.lines.trimInBackground(spaceIDs: profiles.map(\.id))
            ReviewFindings.lines.trimInBackground(spaceIDs: profiles.map(\.id))
            ReviewChecklist.reaches.trimInBackground(spaceIDs: profiles.map(\.id))
            AgreementLog.shared.begin(spaceIDs: profiles.map(\.id))
        }
        let persisted = Persistence.load()
        pendingCloudCleanups = persisted?.pendingCloudCleanups ?? []
        newTaskDrafts = persisted?.newTaskDrafts ?? [:]
        restoreCloudJournals(from: persisted)
        // Not over a state it couldn't read: its tasks would look gone.
        defer { if persisted != nil || !Persistence.hasStoredState { pruneThreads() } }
        let effectiveSettings = PersistedSettings.effective(persisted?.settings)
        circlingHintEnabled = effectiveSettings.agentCirclingHint
        turnStatusEnabled = effectiveSettings.showTurnStatus
        catchUpEnabled = effectiveSettings.showCatchUp
        boardOrder = effectiveSettings.boardOrder
        // Before anything saves: the decision needs this launch's starting point.
        let hasStored = persisted != nil || Persistence.hasStoredState
        decideOnboardingChecklist(
            persisted: persisted,
            hasUnreadableState: persisted == nil && hasStored
        )
        permissionsOnDemand = PermissionsOnDemand.atLaunch(
            saved: persisted?.settings?.permissionsOnDemand, hasStoredState: hasStored
        )
        let loadedProfiles = projectStore.load(
            mirror: persisted?.workspaceProfiles,
            markerPresent: persisted?.projectsFileVersion != nil
        )
        workspaceStore.deletedProfileIDs = projectStore.deletedIDs
        guard let state = persisted, !state.workspaces.isEmpty else {
            workspaceStore.replaceProfiles(loadedProfiles, activeProfileID: activeProfileID)
            if workspaces.isEmpty {
                installInitialHomeWorkspace()
                updateSidebar()
                relayoutForNewSize()
            }
            return
        }
        for workspace in workspaces { workspace.containerView.removeFromSuperview() }
        workspaces.removeAll()

        workspaceStore.replaceProfiles(loadedProfiles, activeProfileID: state.activeProfileID)
        let validProfileIDs = Set(profiles.map { $0.id })
        // A Board an older build saved on another space than its workspace's comes back on its workspace's; where that
        // space's own Board was saved too, that one stays.
        let spacesWithTheirOwnBoard = Set(state.workspaces.compactMap { persistedWS -> String? in
            let space = persistedWS.profileID ?? WorkspaceProfile.defaultID
            let ownsOne = persistedWS.columns.contains { $0.resolvedType == .projectBoard && $0.boardProjectID == space }
            return validProfileIDs.contains(space) && ownsOne ? space : nil
        })

        let missionChildParents = Self.missionChildParents(in: state.workspaces)

        // One Lead per space, never in General (a hand-edited or merged
        // file, a space deleted by an older build): the first one stays.
        var spacesWithALead = Set<String>()
        var restored: [WorkspaceState] = []
        restored.reserveCapacity(state.workspaces.count)
        var claims = RestoreClaims(spacesWithTheirOwnBoard: spacesWithTheirOwnBoard)
        let missionHandoffs = effectiveSettings.missionHandoffsEnabled
        for persistedWS in state.workspaces {
            let persistedProfileID = persistedWS.profileID ?? WorkspaceProfile.defaultID
            let profileID = validProfileIDs.contains(persistedProfileID)
                ? persistedProfileID
                : WorkspaceProfile.defaultID
            let isLead = persistedWS.isLead && profileID != WorkspaceProfile.defaultID
                && spacesWithALead.insert(profileID).inserted
            let workspace = restoreWorkspace(persistedWS, folder: Self.restoredTaskFolder(persistedWS, in: state),
                profileID: profileID, isLead: isLead, missionChildParents: missionChildParents,
                missionHandoffs: missionHandoffs, claims: &claims)
            restored.append(workspace)
            verticalStrip.addSubview(workspace.containerView)
        }
        workspaceStore.replaceWorkspaces(restored)
        restoreTransfers(snapshot: ProcessSnapshot())
        reconcileSquads()
        workspaceStore.drawMissingCharacters()
        if let activeWorkspaceID = state.activeWorkspaceID,
           workspaceStore.selectWorkspace(id: activeWorkspaceID) {
            // Restored by stable identity.
        } else if activeWorkspace == nil, activeProfileID == state.activeProfileID {
            // Saved on an empty space, still there and empty: it shows again.
        } else {
            // A space that is gone since, or an older state: the workspace
            // at the saved position.
            activeWSIndex = min(max(state.activeWorkspaceIndex, 0), max(workspaces.count - 1, 0))
        }
        restoreSidebarState(state.settings)
        for profile in profiles { giveBackStrandedWords(inSpace: profile.id) }
        // Lays out the workspace on screen, which resumes the agents it
        // shows (see NiruxShellView+LazyRestore.swift).
        relayout(animated: false)
        resumeAfterLaunch(
            all: (state.settings?.agentResumeOnLaunch ?? .defaultValue) == .allAtOnce, afterUncleanExit: state.quitByUser != true
        )
        for lead in workspaces where !lead.wordsToGive.isEmpty {
            if let column = lead.leadTerminal { resumeResting(column, in: lead) }
        }
        updateSidebar()
        restoreMergeWaits(now: Date().timeIntervalSince1970)
    }

    struct RestoreClaims {
        var spacesWithTheirOwnBoard = Set<String>()
        var boardSpaces = Set<String>()
        var reviewWorktrees: [String] = []
        var sessions = ClaimedSessionIDs()
    }

    func restoreWorkspace(
        _ persistedWS: PersistedWorkspace, folder: (cwd: String, unverified: Bool), profileID: String,
        isLead: Bool, missionChildParents: [String: String?], missionHandoffs: Bool, claims: inout RestoreClaims
    ) -> WorkspaceState {
        let waits = persistedWS.mergeWaits ?? []
        let waiting = waits.contains { $0.pendingStart != nil }
        let workspace = WorkspaceState(
            id: persistedWS.id ?? UUID().uuidString,
            title: persistedWS.title,
            cwd: folder.cwd,
            profileID: profileID,
            missionID: persistedWS.missionID,
            parentWorkspaceID: persistedWS.parentWorkspaceID ?? persistedWS.id.flatMap { missionChildParents[$0] ?? nil },
            parentIsSettled: persistedWS.parentIsSettled || persistedWS.parentWorkspaceID != nil || persistedWS.missionID == nil
                || persistedWS.id.map { missionChildParents[$0] != nil } == true,
            missionHandoffsEnabled: missionHandoffs,
            startedOutsideNirux: persistedWS.startedOutsideNirux,
            startedByAgent: persistedWS.startedByAgent,
            taskStart: persistedWS.taskStart,
            isLead: isLead,
            reportsToLead: persistedWS.reportsToLead,
            reportsToTask: persistedWS.reportsToTask,
            taskFolder: isLead ? nil : persistedWS.taskFolder,
            firstColumn: waiting ? ColumnState(waitingTask: WaitingTaskView()) : nil,
            createDefaultColumn: false
        )
        workspace.mustVerifyMissionFolder = folder.unverified
        workspace.isResident = persistedWS.isResident && !isLead
        (workspace.wake, workspace.watch) = workspace.isResident ? (persistedWS.wake, persistedWS.watch) : (nil, nil)
        (workspace.message, workspace.asking) = workspace.isResident ? (persistedWS.message, persistedWS.asking) : (nil, nil)
        workspace.mayAsk = Set(persistedWS.mayAsk ?? [])
        // A turn the quit cut, of a Claude it keeps or any: only its end frees it.
        workspace.talkTurn = workspace.isResident ? persistedWS.talkTurn.flatMap { turn in
            turn.agentUUID == nil || persistedWS.columns.contains { $0.agentUUID == turn.agentUUID }
                ? AgentTalkTurn(startedAt: turn.startedAt, agentUUID: turn.agentUUID, inputAt: nil) : nil
        } : nil
        workspace.character = workspace.isResident ? persistedWS.character : nil
        workspace.wokeAt = persistedWS.wokeAt ?? []
        workspace.last = workspace.isResident ? persistedWS.last : nil
        workspace.mergeTold = workspace.isResident ? persistedWS.mergeTold : nil
        // A Lead, or a resident, is never parked.
        workspace.isInactive = persistedWS.isInactive && !workspace.isPinned
        workspace.purpose = persistedWS.purpose
        workspace.usesChrome = persistedWS.usesChrome
        workspace.readOnly = persistedWS.readOnly
        workspace.effort = persistedWS.effort
        workspace.quotaPreference = persistedWS.quotaPreference
        workspace.isImported = persistedWS.isImported
        workspace.phase = persistedWS.phase
        workspace.unknownPhaseRawValue = persistedWS.unknownPhaseRawValue
        workspace.lastSummary = persistedWS.lastSummary
        workspace.lastSummaryIsManual = persistedWS.lastSummaryIsManual
        workspace.lastSummaryIsStatus = persistedWS.lastSummaryIsStatus
        workspace.lastActivityAt = persistedWS.lastActivityAt
        workspace.nextStep = persistedWS.nextStep
        workspace.budgetPassedAt = persistedWS.budgetPassedAt
        workspace.keptInTasksAt = persistedWS.keptInTasksAt
        workspace.lastFinish = persistedWS.lastFinish
        workspace.lastMergedAt = persistedWS.lastMergedAt
        workspace.sessionPulls = persistedWS.sessionPulls ?? []
        workspace.blocker = persistedWS.blocker
        workspace.nextStepIsFromLead = persistedWS.nextStepIsFromLead && persistedWS.nextStep != nil
        workspace.blockerIsFromLead = persistedWS.blockerIsFromLead && persistedWS.blocker != nil
        for (rawValue, run) in persistedWS.reviewRuns ?? [:] {
            if let pass = ReviewPass(rawValue: rawValue) { workspace.reviewRuns[pass] = run }
        }
        workspace.mergeWaits = waits
        workspace.cloudTask = persistedWS.cloudTask
        workspace.cloudAside = persistedWS.cloudAside ?? CloudAside()
        // Its keys drawn as it is read back, before anything it keeps.
        workspace.cloudJournal = isLead || persistedWS.cloudJournal?.leadGeneration != nil ? nil : persistedWS.cloudJournal?.relaunched
        for persistedColumn in persistedWS.columns where !waiting && persistedWS.squad?.sharedBrief == nil {
            restoreColumn(
                persistedColumn,
                in: workspace, isSquadMember: persistedColumn.agentUUID.flatMap { persistedWS.squad?.member($0) } != nil,
                spacesWithTheirOwnBoard: claims.spacesWithTheirOwnBoard,
                restoredBoardSpaces: &claims.boardSpaces,
                restoredReviewWorktrees: &claims.reviewWorktrees,
                claimedSessionIDs: &claims.sessions
            )
        }
        if isLead {
            // Saved by a build before: the column its Claude resumes in, else its first terminal.
            let claude = workspace.columns.first { $0.deferredAgent?.launch.agent == .claude } ?? workspace.columns.first { $0.pty != nil }
            workspace.leadAgentUUID = persistedWS.leadAgentUUID ?? claude?.agentUUID
        }
        workspace.focusedIndex = min(persistedWS.focusedColumnIndex, max(workspace.columns.count - 1, 0))
        workspace.squad = persistedWS.squad
        workspace.wordsToGive = persistedWS.wordsToGive ?? []
        if let squad = workspace.squad {
            workspace.squadPosition = persistedWS.squadPosition ?? SquadPosition(readThrough: squad.messages.last?.number ?? 0, threadSelected: true)
        }
        wireWorkspace(workspace)
        sendSquadMailAgain(in: workspace)
        return workspace
    }

    func restoreSidebarState(_ settings: PersistedSettings?) {
        sidebarFold.chooseWidth(settings?.sidebarWidth ?? SidebarFold.defaultWidth)
        if let expanded = settings?.sidebarExpanded {
            sidebarFold.chosenExpanded = expanded
            sidebar.isExpanded = isSidebarExpanded
        }
    }

    /// Two columns must never append to the same conversation.
    struct ClaimedSessionIDs {
        var claude = Set<String>()
        var codex = Set<String>()
        var grok = Set<String>()
        var agy = Set<String>()
        var agyContinueCwds = Set<String>()
    }

    private func restoreColumn(
        _ persistedColumn: PersistedColumn,
        in workspace: WorkspaceState, isSquadMember: Bool,
        spacesWithTheirOwnBoard: Set<String>,
        restoredBoardSpaces: inout Set<String>,
        restoredReviewWorktrees: inout [String],
        claimedSessionIDs: inout ClaimedSessionIDs
    ) {
        let holdsWorker = workspace.cloudTask.map { $0.workerID == persistedColumn.agentUUID && persistedColumn.agentUUID != nil } == true
        let held = transfers.holds(workspace.id, worker: persistedColumn.agentUUID) && persistedColumn.agentUUID != nil
        switch holdsWorker || held ? .terminal : persistedColumn.resolvedType {
        case .webView:
            workspace.addColumn(webViewURL: persistedColumn.webViewURL ?? "about:blank", isIsolated: persistedColumn.isIsolatedBrowser == true)
        case .claudeCode:
            // Claimed now, for the whole layout: whenever each column
            // resumes (see NiruxShellView+LazyRestore.swift), two never
            // share a session.
            let resumeTarget = Self.claudeRestoreTarget(
                sessionID: persistedColumn.claudeSessionID,
                sessionIsUnprompted: persistedColumn.claudeSessionIsUnprompted == true,
                claimedSessionIDs: &claimedSessionIDs.claude
            )
            addDeferredAgentColumn(
                .claude(resume: resumeTarget, mode: persistedColumn.claudeLaunchMode ?? .default, model: persistedColumn.agentModel),
                restoring: persistedColumn, in: workspace
            )
        case .codex:
            let resumeTarget = Self.agentRestoreTarget(
                sessionID: persistedColumn.codexSessionID,
                claimedSessionIDs: &claimedSessionIDs.codex
            )
            addDeferredAgentColumn(
                .codex(resume: resumeTarget, mode: persistedColumn.codexLaunchMode, model: persistedColumn.agentModel),
                restoring: persistedColumn, in: workspace
            )
        case .grok:
            let target = Self.agentRestoreTarget(sessionID: persistedColumn.grokSessionID?.lowercased(), claimedSessionIDs: &claimedSessionIDs.grok)
            addDeferredAgentColumn(.grok(resume: target, model: persistedColumn.agentModel), restoring: persistedColumn, in: workspace)
        case .agy:
            let effectiveCwd = Self.existingDirectory(persistedColumn.cwd) ?? workspace.cwd
            let resumeTarget = Self.agyRestoreTarget(
                sessionID: persistedColumn.agySessionID,
                cwd: effectiveCwd, allowContinue: !isSquadMember,
                claimedSessionIDs: &claimedSessionIDs.agy,
                claimedContinueCwds: &claimedSessionIDs.agyContinueCwds
            )
            let mode = persistedColumn.agyLaunchMode ?? Self.agyLaunchMode(for: workspace)
            addDeferredAgentColumn(.agy(resume: resumeTarget, mode: mode, model: persistedColumn.agentModel), restoring: persistedColumn, in: workspace)
        case .editor:
            let openFiles = persistedColumn.editorOpenFiles ?? []
            // Non-interactive: a binary or huge file in the persisted tab set
            // must not pop a modal alert during launch.
            workspace.addEditorColumn(
                initialFile: openFiles.first,
                workspaceCwd: persistedColumn.cwd,
                interactive: false
            )
            if let editor = workspace.columns.last?.editorColumn {
                wireEditor(editor)
                // Re-open the rest of the tabs in their persisted order, then
                // restore the active one.
                for path in openFiles.dropFirst() {
                    editor.open(path: path, interactive: false)
                }
                if let active = persistedColumn.editorActiveFile,
                   openFiles.contains(active),
                   active != openFiles.first {
                    editor.switchTo(path: active)
                }
            }
        case .projectBoard:
            // Its workspace's space, whatever an older build saved (it could
            // show another). One Board per space, none in a space without its
            // team: the other comes back as a terminal, as in an older build.
            let projectID = workspace.profileID
            let wasSwitched = persistedColumn.boardProjectID.map { $0 != projectID } ?? false
            if !hasTeam(inSpace: projectID)
                || restoredBoardSpaces.contains(projectID)
                || wasSwitched && spacesWithTheirOwnBoard.contains(projectID) {
                workspace.addColumn(agentUUID: persistedColumn.agentUUID ?? UUID().uuidString)
            } else {
                restoredBoardSpaces.insert(projectID)
                let board = makeProjectBoard(projectID: projectID, offersSettings: false)
                workspace.addProjectBoardColumn(board)
                board.reload()
            }
        case .branchReview:
            // One review per worktree: a second one (a hand-edited state)
            // comes back as a terminal, as in an older build.
            if restoredReviewWorktrees.contains(where: { Self.isSameFolder($0, persistedColumn.cwd) }) {
                workspace.addColumn(agentUUID: persistedColumn.agentUUID ?? UUID().uuidString)
            } else {
                restoredReviewWorktrees.append(persistedColumn.cwd)
                // It loads its page and reads the branch once its
                // workspace shows (`scheduleBranchReviewsOnScreen`).
                workspace.addBranchReviewColumn(makeBranchReview(
                    worktree: persistedColumn.cwd, branch: persistedColumn.reviewBranch, workspaceID: workspace.id
                ))
            }
        case .terminal:
            workspace.addColumn(agentUUID: persistedColumn.agentUUID ?? UUID().uuidString,
                                cwd: Self.existingDirectory(persistedColumn.cwd) ?? workspace.cwd)
            workspace.columns.last?.restoredAgy = persistedColumn.agySessionID.map { ($0, Date().timeIntervalSince1970) }
        }
        // Clamp into the drag bounds: a hand-edited or corrupt widthPreset
        // must not restore an invisible sliver or an over-wide column.
        let fraction = CGFloat(persistedColumn.widthPreset)
        workspace.columns.last?.restoreWidth(
            min(WorkspaceState.maxWidthFraction, max(WorkspaceState.minWidthFraction, fraction)),
            unfit: persistedColumn.unfitPreset.map { CGFloat($0) }
        )
    }

    /// An agent column back without its agent, which starts later (see
    /// NiruxShellView+LazyRestore.swift).
    private func addDeferredAgentColumn(
        _ launch: AgentLaunch,
        restoring persistedColumn: PersistedColumn,
        in workspace: WorkspaceState
    ) {
        workspace.addColumn(
            deferredAgent: DeferredAgentLaunch(
                launch: launch,
                // Hand-edited state shows like a title Nirux saved.
                title: DeferredAgentLaunch.sessionTitle(fromTerminalTitle: persistedColumn.lastAgentTitle),
                lastStatus: persistedColumn.lastAgentStatus,
                asked: persistedColumn.lastAgentQuestion,
                // Where its space resumes work, and Resume can't open another conversation; a question waits for the user.
                goesOn: workspace.isResident && persistedColumn.lastAgentStatus == .working && persistedColumn.lastAgentQuestion == nil
                    && launch.sessionID != nil
                    && SpaceDefaultsStore.defaults(forSpace: workspace.profileID).resumesWorkOnRelaunch
            ),
            agentUUID: persistedColumn.agentUUID ?? UUID().uuidString,
            cwd: Self.existingDirectory(persistedColumn.cwd)
        )
        guard let column = workspace.columns.last else { return }
        column.restoredColumn = persistedColumn
        column.onResumeDeferredAgent = { [weak self, weak workspace, weak column] in
            guard let self, let workspace, let column, self.resumeDeferredAgent(column, in: workspace) else { return }
            self.updateSidebar()
        }
    }

    /// An agent resumes in the directory it ran in — its conversation's
    /// project — unless that directory is gone (a removed worktree).
    static func existingDirectory(_ path: String) -> String? {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
            ? path
            : nil
    }

    /// Claim an exact session once per restore pass. Missing, malformed and
    /// duplicate IDs require explicit selection instead of guessing. Both
    /// agents use UUIDs; anything else (a hand-edited `--flag`) would be
    /// parsed as an option.
    static func agentRestoreTarget(
        sessionID: String?, claimedSessionIDs: inout Set<String>
    ) -> AgentResumeTarget {
        guard let sessionID, UUID(uuidString: sessionID) != nil,
              claimedSessionIDs.insert(sessionID).inserted else {
            return .picker
        }
        return .session(sessionID)
    }

    /// Nil launches a fresh `claude`: the column's last session was never
    /// prompted, so there is nothing to resume or to pick.
    static func claudeRestoreTarget(
        sessionID: String?, sessionIsUnprompted: Bool, claimedSessionIDs: inout Set<String>
    ) -> AgentResumeTarget? {
        if sessionID == nil, sessionIsUnprompted { return nil }
        return agentRestoreTarget(sessionID: sessionID, claimedSessionIDs: &claimedSessionIDs)
    }

    /// Claim an exact Antigravity conversation once per restore pass. When no
    /// exact UUID was stored, `.picker` (`agy --continue`) is claimed at most
    /// once per working directory so duplicate un-ID'd columns in the same
    /// folder don't attach to the same conversation; subsequent ones start
    /// fresh (`nil`), as does a duplicate exact session ID.
    static func agyRestoreTarget(
        sessionID: String?,
        cwd: String, allowContinue: Bool = true,
        claimedSessionIDs: inout Set<String>,
        claimedContinueCwds: inout Set<String>
    ) -> AgentResumeTarget? {
        if let sessionID, UUID(uuidString: sessionID) != nil {
            return claimedSessionIDs.insert(sessionID).inserted ? .session(sessionID) : nil
        }
        // The latest conversation in a squad's folder may belong to another member.
        guard allowContinue else { return nil }
        let url = URL(fileURLWithPath: cwd).standardizedFileURL
        let key = url.path.realPath ?? url.path
        return claimedContinueCwds.insert(key).inserted ? .picker : nil
    }

    @discardableResult
    func saveState(snapshot: ProcessSnapshot? = nil) -> Bool {
        // projects.json first: a crash in between leaves new spaces with an
        // old mirror, which the marker rule handles (see ProjectStore).
        reconcileSquads()
        projectStore.save(workspaceStore.profiles)
        var state = persistedState(snapshot: snapshot)
        if quitsByUser { state.quitByUser = true }
        let roles = workspaces.lazy.filter { !$0.isClosing && ($0.isResident || ($0.squad != nil && !$0.isThreadOnly)) }
        AgyRoleHook.mirror(tasks: Set(roles.map(\.id)))
        return Persistence.save(state)
    }

    /// Mission children saved before sub-tasks kept their parent, with
    /// their parent decided, by workspace id: their Mission's parent when
    /// that one is a task (see `isTask`), else nil (the top level, as for a
    /// Lead's tasks, even a deleted space's former Lead). Left out, to ask
    /// again at the next restore: those it can't tell yet (the ledger
    /// unreadable, the parent's folder missing or its repository not found,
    /// as on a volume not mounted yet; see `isSurelyNoTask`). Once
    /// decided, a workspace's parent is settled (`parentIsSettled`): Move Out
    /// of “<task>” is never undone.
    static func missionChildParents(in workspaces: [PersistedWorkspace]) -> [String: String?] {
        let children = workspaces.filter { !$0.parentIsSettled && $0.parentWorkspaceID == nil && $0.missionID != nil }
        let store = MissionStore.shared
        guard !children.isEmpty, store.ensureLoaded() else { return [:] }
        let parentByMission = Dictionary(
            store.missions.filter { $0.reportsToLead != true }.map { ($0.id, $0.parentWorkspaceID) },
            uniquingKeysWith: { first, _ in first }
        )
        var parents: [String: String?] = [:]
        for child in children {
            guard let id = child.id, let missionID = child.missionID else { continue }
            guard let parentID = parentByMission[missionID], parentID != id,
                  let parent = workspaces.first(where: { $0.id == parentID }), !parent.isLead
            else {
                parents[id] = .some(nil)
                continue
            }
            if taskLocation(cwd: parent.cwd) != nil {
                parents[id] = parentID
            } else if isSurelyNoTask(cwd: parent.cwd) {
                parents[id] = .some(nil)
            }
        }
        return parents
    }

    /// The layout on screen, with the saved settings (`unsaved(now:)` when
    /// none load), the sidebar's state and the Getting Started
    /// checklist's. Meant to be saved: a restored agent
    /// column that has launched drops its restore state.
    func persistedState(snapshot: ProcessSnapshot? = nil, now: Date = Date()) -> PersistedState {
        let snapshot = snapshot ?? ProcessSnapshot()
        var settings = OnboardingChecklist.settings(
            Persistence.load()?.settings ?? .unsaved(now: now), recording: onboardingState
        )
        // The shell is the source of truth for sidebar state and the Board's order — carry the rest.
        settings.sidebarWidth = sidebarFold.preferredWidth
        settings.sidebarExpanded = sidebarFold.chosenExpanded
        settings.boardOrder = boardOrder
        if let permissionsOnDemand { settings.permissionsOnDemand = permissionsOnDemand }
        settings.leadShares = savedLeadShares
        let keptWorkspaces = workspaces.filter { !$0.isClosing }
        return PersistedState(
            workspaces: keptWorkspaces.map { persistedWorkspace($0, snapshot: snapshot) },
            activeWorkspaceIndex: keptWorkspaces.firstIndex { $0 === activeWorkspace } ?? 0,
            settings: settings,
            workspaceProfiles: workspaceStore.profiles,
            activeProfileID: activeProfileID,
            activeWorkspaceID: activeWorkspace?.id,
            // Only when projects.json holds these spaces; see ProjectStore.
            projectsFileVersion: projectStore.isFileCurrent ? ProjectStore.schemaVersion : nil,
            workspaceCwdsAreTaskFolders: true,
            pendingCloudCleanups: pendingCloudCleanups.isEmpty ? nil : pendingCloudCleanups,
            newTaskDrafts: newTaskDrafts.isEmpty ? nil : newTaskDrafts,
            retiringCloudJournals: cloudJournalCenter.retiring.isEmpty ? nil : LossyArray(cloudJournalCenter.retiring)
        )
    }

    func persistedWorkspace(_ workspace: WorkspaceState, snapshot: ProcessSnapshot) -> PersistedWorkspace {
        PersistedWorkspace(
            id: workspace.id, title: workspace.title,
            cwd: Self.persistedWorkspaceCwd(for: workspace),
            columns: persistedColumns(of: workspace, snapshot: snapshot),
            focusedColumnIndex: workspace.focusedIndex < workspace.rowCount ? workspace.focusedIndex : workspace.frontReturnIndex,
            profileID: workspace.profileID,
            isInactive: workspace.isInactive,
            missionID: workspace.missionID,
            parentWorkspaceID: workspace.parentWorkspaceID,
            parentIsSettled: workspace.parentIsSettled,
            purpose: workspace.purpose,
            phase: workspace.phase,
            unknownPhaseRawValue: workspace.unknownPhaseRawValue,
            lastSummary: workspace.lastSummary,
            lastSummaryIsManual: workspace.lastSummaryIsManual,
            // Quit while the next line was on its way: that turn's is unknown.
            lastSummaryIsStatus: workspace.lastSummaryIsStatus && workspace.awaitedTurnStatus == nil,
            lastActivityAt: workspace.lastActivityAt,
            nextStep: workspace.nextStep,
            blocker: workspace.blocker,
            nextStepIsFromLead: workspace.nextStepIsFromLead,
            budgetPassedAt: workspace.budgetPassedAt,
            keptInTasksAt: workspace.keptInTasksAt,
            lastFinish: workspace.lastFinish,
            lastMergedAt: workspace.lastMergedAt,
            sessionPulls: workspace.sessionPulls.isEmpty ? nil : workspace.sessionPulls,
            blockerIsFromLead: workspace.blockerIsFromLead,
            reviewRuns: workspace.reviewRuns.isEmpty ? nil : Dictionary(
                uniqueKeysWithValues: workspace.reviewRuns.map { ($0.key.rawValue, $0.value) }
            ),
            startedOutsideNirux: workspace.startedOutsideNirux,
            startedByAgent: workspace.startedByAgent,
            taskStart: workspace.taskStart,
            isImported: workspace.isImported,
            isResident: workspace.isResident,
            wake: workspace.isResident ? workspace.wake : nil,
            character: workspace.isResident ? workspace.character : nil,
            wokeAt: workspace.wokeAt.isEmpty ? nil : workspace.wokeAt,
            last: workspace.last,
            watch: workspace.isResident ? workspace.watch : nil,
            mergeTold: workspace.isResident ? workspace.mergeTold : nil,
            message: workspace.isResident ? workspace.message : nil,
            asking: workspace.isResident ? workspace.asking : nil,
            mayAsk: workspace.mayAsk.isEmpty ? nil : workspace.mayAsk.sorted(),
            talkTurn: workspace.isResident ? workspace.talkTurn : nil,
            isLead: workspace.isLead,
            leadAgentUUID: workspace.isLead ? workspace.leadAgentUUID : nil,
            reportsToLead: workspace.reportsToLead,
            reportsToTask: workspace.reportsToTask,
            taskFolder: workspace.taskFolder,
            mustVerifyMissionFolder: workspace.mustVerifyMissionFolder,
            mergeWaits: workspace.mergeWaits.isEmpty ? nil : workspace.mergeWaits,
            usesChrome: workspace.usesChrome,
            readOnly: workspace.readOnly,
            effort: workspace.effort,
            quotaPreference: workspace.quotaPreference,
            cloudTask: workspace.cloudTask,
            cloudJournal: workspace.isLead || workspace.cloudJournal?.leadGeneration != nil ? nil : workspace.cloudJournal,
            cloudAside: workspace.cloudAside.isEmpty ? nil : workspace.cloudAside,
            squad: workspace.squad,
            squadPosition: workspace.squad == nil ? nil : workspace.squadPosition,
            wordsToGive: workspace.wordsToGive.isEmpty ? nil : workspace.wordsToGive)
    }

    private func persistedColumns(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> [PersistedColumn] {
        // The front editor column isn't restored: what it showed was a look.
        workspace.columns.filter { $0.waitingTask == nil && !$0.isFront && $0.view !== workspace.thread }.map { column in
            var persisted = persistedColumn(column, in: workspace, snapshot: snapshot)
            persisted.unfitPreset = column.unfitFraction.map(Double.init)
            return persisted
        }
    }

    func persistedColumn(
        _ col: ColumnState,
        in workspace: WorkspaceState,
        snapshot: ProcessSnapshot
    ) -> PersistedColumn {
        if col.projectBoard != nil {
            // The workspace's folder: an older build opens a terminal there. No space: it is the workspace's, which the
            // builds that read one take without it.
            return PersistedColumn(
                widthPreset: Double(col.widthFraction), cwd: workspace.cwd, columnType: .projectBoard,
                webViewURL: nil, claudeLaunchMode: nil, codexLaunchMode: nil
            )
        }
        if let review = col.branchReview {
            // The reviewed worktree: an older build opens a terminal there.
            return PersistedColumn(
                widthPreset: Double(col.widthFraction), cwd: review.worktree, columnType: .branchReview,
                webViewURL: nil, claudeLaunchMode: nil, codexLaunchMode: nil, reviewBranch: review.branch
            )
        }
        let foregroundProcess = col.pty?.foregroundProcess(snapshot: snapshot)
        if var restored = col.restoredColumn {
            // Nothing to inspect yet (a save while queued hooks replay at
            // launch, or while rc files load): keep the restored state.
            if Self.isLaunchingRestoredAgent(
                foreground: foregroundProcess,
                shellPID: col.pty?.shellPID ?? 0,
                hasExited: col.pty?.hasExited ?? true
            ) {
                restored.widthPreset = Double(col.widthFraction)
                restored.agentUUID = col.agentUUID
                return restored
            }
            col.restoredColumn = nil
        }
        var kind: ColumnKind
        var webURL: String?
        var editorOpenFiles: [String]?
        var editorActiveFile: String?
        var claudeMode: ClaudeLaunchMode?
        var claudeRestore: ClaudeSessionTracker.Restore?
        var codexMode: CodexLaunchMode?
        var agyMode: AgyLaunchMode?
        var grokSessionID: String?
        if col.isEditor {
            kind = .editor
            webURL = nil
            if let editor = col.editorColumn {
                editorOpenFiles = editor.openPaths.isEmpty ? nil : editor.openPaths
                editorActiveFile = editor.activePath
            }
        } else if col.isWebView {
            kind = .webView
            webURL = col.webViewColumn?.currentURL
        } else if let foregroundProcess {
            switch foregroundProcess.agent {
            case .claude?:
                kind = .claudeCode; webURL = nil
                claudeMode = ClaudeLaunchMode.detect(arguments: foregroundProcess.arguments)
                claudeRestore = col.persistedClaudeRestore(foregroundProcess: foregroundProcess)
            case .codex?:
                kind = .codex; webURL = nil
                codexMode = CodexLaunchMode.detect(arguments: foregroundProcess.arguments) ?? .default
            case .grok? where foregroundProcess.interactiveAgent == .grok:
                kind = .grok; webURL = nil
                let sessions = GrokCLI.sessionIDs(of: foregroundProcess)
                grokSessionID = sessions.count == 1 ? sessions.first : nil
            case .agy? where foregroundProcess.interactiveAgent == .agy:
                kind = .agy; webURL = nil
                agyMode = AgyLaunchMode.detect(arguments: foregroundProcess.arguments) ?? .default
            default: kind = .terminal; webURL = nil
            }
        } else {
            kind = .terminal; webURL = nil
        }
        if let handed = col.handedClaudeSessionID {
            if claudeRestore?.sessionID == handed {
                col.handedClaudeSessionID = nil
            } else {
                kind = .claudeCode
                webURL = nil
                claudeRestore = .resume(handed)
            }
        }
        let agySession: String? = switch kind {
        case .agy: col.persistedAgySessionID(foregroundProcess: foregroundProcess)
        case .terminal where col.lastAgyConversation != nil && lastCLI(of: col, in: workspace) == .agy: col.lastAgyConversation
        default: nil
        }
        // What the column says next launch, until its agent resumes.
        let isAgent = [.claudeCode, .codex, .agy, .grok].contains(kind)
        return PersistedColumn(
            widthPreset: Double(col.widthFraction),
            cwd: col.editorColumn?.workspaceCwd ?? col.pty?.childCwd ?? workspace.cwd,
            columnType: kind,
            webViewURL: webURL,
            isIsolatedBrowser: col.webViewColumn?.isIsolated,
            editorOpenFiles: editorOpenFiles,
            editorActiveFile: editorActiveFile,
            claudeLaunchMode: claudeMode,
            codexLaunchMode: codexMode,
            agyLaunchMode: agyMode,
            agentModel: isAgent ? foregroundProcess.flatMap { AgentModels.launchModel(arguments: $0.arguments) } : nil,
            codexSessionID: kind == .codex
                ? col.persistedCodexSessionID(foregroundProcess: foregroundProcess) ?? foregroundProcess.flatMap { front in
                    guard workspace.isResident, let id = col.provenCodexSessionID(of: front), UUID(uuidString: id) != nil else { return nil }
                    return id
                } : nil,
            claudeSessionID: claudeRestore?.sessionID,
            claudeSessionIsUnprompted: claudeRestore == .fresh ? true : nil,
            agySessionID: agySession,
            grokSessionID: kind == .grok ? grokSessionID : nil,
            agentUUID: col.agentUUID,
            lastAgentTitle: isAgent ? DeferredAgentLaunch.sessionTitle(fromTerminalTitle: col.terminalTitle) : nil,
            lastAgentStatus: isAgent ? col.pty.map { PersistedAgentStatus($0.cachedAgentState) } : nil,
            lastAgentQuestion: isAgent ? (col.pty?.agentAskedQuestion(foreground: foregroundProcess) ?? col.pty?.agentAttentionReason)?.asked : nil
        )
    }

    /// A restored agent column is still launching while its shell hasn't
    /// started, or is itself still running the `-c` launch command (the
    /// agent's exit `exec`s a plain interactive shell, dropping `-c`).
    static func isLaunchingRestoredAgent(
        foreground: ForegroundProcess?,
        shellPID: pid_t,
        hasExited: Bool
    ) -> Bool {
        guard !hasExited else { return false }
        guard let foreground else { return true }
        return foreground.instance.pid == shellPID && foreground.hasFlag("-c")
    }

    static func restoredTaskFolder(_ task: PersistedWorkspace, in state: PersistedState) -> (cwd: String, unverified: Bool) {
        guard task.mustVerifyMissionFolder || state.workspaceCwdsAreTaskFolders != true else { return (task.cwd, false) }
        if let folder = task.taskFolder { return (folder, false) }
        return (task.cwd, task.mustVerifyMissionFolder || task.missionID != nil)
    }

    static func persistedWorkspaceCwd(for workspace: WorkspaceState) -> String {
        workspace.cwd
    }
}
