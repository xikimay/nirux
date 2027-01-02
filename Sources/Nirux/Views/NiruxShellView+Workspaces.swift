import AppKit

// MARK: - Workspaces & Sidebar Toggle

extension NiruxShellView {
    enum VDir { case up, down }
    enum SpaceDir { case previous, next }

    /// The space's workspaces as the strip stacks them: as the sidebar lists them, the tasks under Finished at the
    /// end of Tasks, folded or not.
    var visibleWorkspaceIndices: [Int] { listedOrder(workspaceStore.visibleWorkspaceIndices, unfolded: true) }

    var activeVisibleWorkspacePosition: Int? { visibleWorkspaceIndices.firstIndex(of: activeWSIndex) }

    func addWorkspace(
        title: String? = nil,
        purpose: String? = nil,
        cwd: String? = nil,
        agent: CodingAgent? = nil,
        agentModel: String? = nil,
        usesChrome: Bool = false,
        profileID requestedProfileID: String? = nil,
        workspaceID: String = UUID().uuidString,
        initialAgentUUID: String = UUID().uuidString,
        missionID: String? = nil,
        parentWorkspaceID: String? = nil,
        reportsToLead: Bool = false,
        reportsToTask: Bool = false,
        deliveredHandover: Bool = false,
        worktreeBranch: String? = nil,
        startedOutsideNirux: Bool = false,
        codexMode: CodexLaunchMode? = nil,
        readOnly: Bool = false,
        effort: AgentEffort? = nil,
        isImported: Bool = false,
        startedByAgent: Bool = false,
        taskStart: TaskStart? = nil,
        setupScript: URL? = nil,
        isLead: Bool = false,
        taskFolder: String? = nil,
        waitingStart: MergeWait? = nil,
        threadOnly: Squad? = nil,
        activate: Bool = true,
        fadesBackdrop: Bool = false
    ) {
        // In the background (a task its Lead started): no selection, no
        // focus, no slide; the user stays where they type.
        // Its picture slides away while the interface may move only, of what
        // shows at rest: a crossing on its way ends, and a pass under the bar.
        if activate {
            closeSpacePlan(going: nil, animated: false)
            endSpaceCrossing()
            endUnderBar()
        }
        let snapshot = activate && agentLightsMayMove ? FrozenView.freeze(viewport) : nil

        let targetProfileID = workspaceStore.targetProfileID(for: requestedProfileID)
        // A space with anchors opens a plain workspace in its default
        // folder, never in the home folder (docs/design/spaces.md).
        let wsCwd = cwd ?? defaultFolder(forSpace: targetProfileID)
        let workspace = WorkspaceState(
            id: workspaceID,
            // Unnamed: its folder's name (docs/design/spaces.md, "One door: ⌘N").
            title: title ?? NewTask.folderTitle(wsCwd, home: sideEffects.homeDirectory()),
            cwd: wsCwd,
            profileID: targetProfileID,
            missionID: missionID,
            parentWorkspaceID: subtaskParentID(parentWorkspaceID),
            missionHandoffsEnabled: Self.currentMissionHandoffsEnabled(),
            startedOutsideNirux: startedOutsideNirux,
            startedByAgent: startedByAgent,
            taskStart: taskStart,
            isLead: isLead,
            reportsToLead: reportsToLead,
            reportsToTask: reportsToTask,
            taskFolder: taskFolder,
            initialAgentUUID: initialAgentUUID,
            firstColumn: waitingStart.map { _ in ColumnState(waitingTask: WaitingTaskView()) },
            createDefaultColumn: threadOnly == nil
        )
        workspace.squad = threadOnly
        workspace.purpose = purpose
        workspace.usesChrome = usesChrome
        workspace.readOnly = readOnly
        workspace.effort = effort
        workspace.isImported = isImported
        workspace.mergeWaits = waitingStart.map { [$0] } ?? []
        wireWorkspace(workspace)
        workspaceStore.appendWorkspace(workspace, activate: activate)
        verticalStrip.addSubview(workspace.containerView)
        relayout(animated: false)
        updateSidebar()
        if activate { focusActiveTerminal(in: window) }

        // The setup script, then the agent, in the new workspace's terminal.
        // Never for a workspace opened from outside Nirux.
        let setupScript = startedOutsideNirux ? nil : setupScript
        if let agent {
            launchAgent(
                agent, model: agentModel, in: workspace, deliveredHandover: deliveredHandover,
                worktreeBranch: worktreeBranch, setupScript: setupScript, codexMode: codexMode
            )
        } else if let setupScript, let column = workspace.columns.first {
            sideEffects.launchAgent(column, setupCommand(setupScript, in: workspace, then: nil), nil, nil)
        }

        // Its first terminal comes in, in the middle of the window.
        if activate, let column = workspace.columns.first { arrive(column, in: workspace) }
        if let snapshot, fadesBackdrop, agentLightsMayMove {
            // A task born from the ⌘N sheet (NiruxShellView+TaskBirth).
            fadeAwayUnderNewWorkspace(snapshot)
        } else if let snapshot {
            viewport.addSubview(snapshot)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                snapshot.animator().alphaValue = 0
                snapshot.animator().frame.origin.y += self.viewport.bounds.height * 0.5
            }
            sideEffects.afterCommit(0.3) { snapshot.removeFromSuperview() }
        }
    }

    /// `id` when it names an open task (see `isTask`).
    func subtaskParentID(_ id: String?) -> String? {
        guard let id, let parent = workspaces.first(where: { $0.id == id && !$0.isClosing }), Self.isTask(parent) else { return nil }
        return parent.id
    }

    /// What can have sub-tasks (docs/design/spaces.md, "Sub-tasks under their
    /// task"): a workspace in a git worktree, as ⌘N and the Lead start
    /// tasks, or a task without a repository in its folder. Not the main
    /// checkout, where worktrees an agent opens are tasks of their own, nor
    /// the Lead (its tasks are the space's list itself). Reads a file or
    /// two (see `taskLocation(of:)`): asked when a menu opens or a
    /// workspace does; on a sidebar refresh, only for one whose work is over
    /// (`finish(of:missions:leads:now:)`).
    static func isTask(_ workspace: WorkspaceState) -> Bool {
        !workspace.isLead && (workspace.isFolderTask || taskLocation(of: workspace) != nil)
    }

    /// `taskLocation(cwd:)` for a workspace, kept once found: its folder
    /// never moves. Kept while that folder is there and its worktree's
    /// `.git` file stays as it was (two stats), read again otherwise: a
    /// worktree removed is no task, one re-added or repaired may be another
    /// repository's.
    static func taskLocation(of workspace: WorkspaceState) -> FolderIdentity? {
        guard !workspace.isWaitingTask, !workspace.isThreadOnly else { return nil }
        if let cached = workspace.taskLocationCache, FileManager.default.fileExists(atPath: workspace.cwd),
           modificationDate(of: cached.gitFile) == cached.gitFileDate {
            return cached.location
        }
        workspace.taskLocationCache = taskLocationAndGitFile(cwd: workspace.cwd).flatMap { found in
            modificationDate(of: found.gitFile).map { (found.location, found.gitFile, $0) }
        }
        return workspace.taskLocationCache?.location
    }

    static func modificationDate(of path: String) -> Date? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    /// Where a task works, from its linked worktree's `.git` file (no git):
    /// its repository's common git dir, and its folder as it is in the main
    /// checkout, so routing's anchor rule finds the space's repository or
    /// folder of it. Nil outside a linked worktree, or with the folder gone.
    nonisolated static func taskLocation(cwd: String) -> FolderIdentity? {
        taskLocationAndGitFile(cwd: cwd)?.location
    }

    /// A folder that is surely no task: in a main checkout, a submodule, or
    /// outside git. False when it can't tell, as for a linked worktree whose
    /// repository can't be found now (a volume not mounted yet) or a `.git`
    /// file it can't read: ask again later.
    nonisolated static func isSurelyNoTask(cwd: String) -> Bool {
        guard let folder = cwd.realPath else { return false }
        var url = URL(fileURLWithPath: folder)
        while true {
            let gitPath = url.appendingPathComponent(".git").path
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory) {
                if isDirectory.boolValue { return true }
                guard let contents = try? String(contentsOfFile: gitPath, encoding: .utf8) else { return false }
                return worktreeGitDir(contents: contents, root: url.path) == nil
            }
            let parent = url.deletingLastPathComponent()
            guard url.path != "/", parent.path != url.path else { return true }
            url = parent
        }
    }

    private nonisolated static func taskLocationAndGitFile(cwd: String) -> (location: FolderIdentity, gitFile: String)? {
        // Resolved, so the worktree found walking up is too.
        guard let folder = cwd.realPath, let worktree = linkedWorktree(holding: folder),
              // `<common dir>/worktrees/<id>`.
              let commonDir = ((worktree.gitDir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent.realPath
        else { return nil }
        // A bare repository has no main checkout: the worktree stands in.
        let mainCheckout = (commonDir as NSString).lastPathComponent == ".git"
            ? (commonDir as NSString).deletingLastPathComponent : worktree.root
        let inside = String(folder.dropFirst(worktree.root.count))
        return (FolderIdentity(path: mainCheckout + inside, commonDir: commonDir, topLevel: mainCheckout), worktree.root + "/.git")
    }

    /// The sheet's repository for a sub-task of `task`: the one of its space
    /// the task works in, or a folder of it, by key; nil when ⌘N can't
    /// start there (a folder holding the whole checkout is in no
    /// repository).
    func subtaskRepositoryKey(of task: WorkspaceState) -> String? {
        guard !task.isLead, let location = Self.taskLocation(of: task),
              let space = profiles.first(where: { $0.id == task.profileID }),
              let anchor = SpaceRouting.anchoring(location, in: [space])?.anchor, let key = anchor.key,
              newTaskRepositories(of: space).contains(where: { $0.key == key })
        else { return nil }
        if case .folder(let path) = anchor.kind, let checkout = location.topLevel, !SpaceRouting.contains(checkout, path) {
            return nil
        }
        return key
    }

    /// The card menu's and the menu bar's New Sub-task…: a task, active.
    /// A task without a repository has its sub-tasks in folders inside its
    /// own, while that folder is there; a worktree's work in its repository,
    /// so its space must have that repository (General never has one).
    func offersSubtask(_ workspace: WorkspaceState) -> Bool {
        subtaskPlace(of: workspace) != nil
    }

    /// Where `offersSubtask`'s sub-tasks work: the task's folder, or its
    /// repository by key; nil when it offers none. Reads a file or two.
    func subtaskPlace(of workspace: WorkspaceState) -> NewTaskPanel.ParentTask.Place? {
        guard !workspace.isInactive, !workspace.isLead else { return nil }
        if let folder = workspace.taskFolder { return NiruxURLRequest.directoryExists(folder) ? .folder(folder) : nil }
        guard workspace.profileID != WorkspaceProfile.defaultID, let key = subtaskRepositoryKey(of: workspace) else { return nil }
        return .repository(key: key)
    }

    /// Startup prompt for a freshly launched agent. The handover line is
    /// only added when this very request delivered one: a handover file that
    /// merely exists in the folder (committed to the branch, left by an
    /// earlier session, shipped in a downloaded archive) is never followed.
    nonisolated static func agentStartupPrompt(
        agent: CodingAgent, deliveredHandover: Bool, isMission: Bool
    ) -> String? {
        startupPrompt(
            agent: agent, deliveredHandover: deliveredHandover,
            mission: isMission ? (agent == .claude ? typedAnswerMission : waitingMission) : nil
        )
    }

    nonisolated static func startupPrompt(
        agent: CodingAgent, deliveredHandover: Bool, mission: String?
    ) -> String? {
        var instructions: [String] = []
        if deliveredHandover {
            let handoverName = HandoverFile.filename(for: agent)
            instructions.append("Read \(handoverName) for full context, then proceed with the next steps described there.")
        }
        if let mission { instructions.append(mission) }
        return instructions.isEmpty ? nil : instructions.joined(separator: " ")
    }

    private nonisolated static let missionAskEndGuide = "Status 4 means the Mission is over or unavailable; do not retry. "
        + "Status 5 means the question was retired. Continue with the new prompt without retrying that ask. "
        + "Report the final result with \"$NIRUX_CLI_PATH\" --mission completed --message \"...\"."

    /// A Claude Code child: Nirux types the answer into its prompt, or its
    /// hook brings it in (`MissionWaitHook`).
    nonisolated static let typedAnswerMission = "This is a Nirux mission workspace. To ask the parent agent, run "
        + "\(MissionEventCLI.askCommand) "
        + "(at most \(MissionEventCLI.maxMessageLength) characters, the recommendation "
        + "\(MissionEventCLI.maxRecommendationLength)), then end your turn: Nirux types the answer into your prompt, "
        + "or brings it in through its hook, as a message starting with \(MissionPromptText.prefix). "
        + "\(MissionEventCLI.askGuide) If it exits with status 3, run the exact same command again: it does not ask twice. "
        + missionAskEndGuide

    /// A Codex child, and every child before Nirux typed answers: `ask`
    /// waits for the answer.
    nonisolated static let waitingMission = "This is a Nirux mission workspace. Ask the parent and wait safely with "
        + "\(MissionEventCLI.askCommand) "
        + "(at most \(MissionEventCLI.maxMessageLength) characters, the recommendation "
        + "\(MissionEventCLI.maxRecommendationLength)); the command output is the parent's answer. "
        + "\(MissionEventCLI.askGuide) "
        + "It waits up to \(Int(MissionEventCLI.defaultWaitTimeout)) seconds, so allow it a shell-tool timeout "
        + "of at least 120 seconds. If it exits with status 3, or your shell tool stops it before it "
        + "prints anything, run the exact same command again: it resumes the same question. "
        + missionAskEndGuide

    /// `worktreeBranch` is the branch read back from the checkout
    /// (`GitWorktree.currentBranch(at:)`) of a worktree workspace Nirux just
    /// opened; nil when unreadable, detached, or not a worktree workspace. It
    /// names the Claude session (see `SessionName`).
    func launchAgent(
        _ agent: CodingAgent, model: String?,
        in workspace: WorkspaceState,
        deliveredHandover: Bool,
        worktreeBranch: String?,
        setupScript: URL?,
        codexMode: CodexLaunchMode? = nil
    ) {
        guard let col = workspace.columns[safe: workspace.focusedIndex],
              let launch = Self.launch(of: agent, resume: nil, model: model, in: workspace, codexMode: codexMode)
        else { return }
        let prompt = workspace.isLead && agent != .claude
            ? (agent == .agy ? Self.agyLeadPrompt : "You are this space’s Lead. Read list_tasks and wait for the user.")
            : Self.agentStartupPrompt(agent: agent, deliveredHandover: deliveredHandover, isMission: workspace.missionID != nil)
        let cmd = freshAgentCommand(
            launch, in: workspace, column: col, launchDirectory: workspace.cwd, worktreeBranch: worktreeBranch,
            handoverPrompt: prompt
        )
        sideEffects.launchAgent(col, cmd, agent, setupScript.map { setupCommand($0, in: workspace, then: nil) })
    }

    func freshAgentCommand(
        _ launch: AgentLaunch, in workspace: WorkspaceState, column: ColumnState? = nil, launchDirectory: String,
        worktreeBranch: String?, handoverPrompt: String? = nil, settingsFiles: [String: String]? = nil, executablePath: String? = nil
    ) -> String {
        if launch.agent == .agy { AgentHookInstaller.installAgyHooksIfInstalling() }
        return agentCommand(
            launch, in: workspace, column: column, launchDirectory: launchDirectory,
            resumeDirectory: launch.sessionID == nil ? nil : launchDirectory,
            sessionName: SessionName.make(
                worktreeBranch: worktreeBranch,
                spaceName: workspaceStore.profiles.first { $0.id == workspace.profileID }?.name,
                isDefaultSpace: workspace.profileID == WorkspaceProfile.defaultID
            ),
            handoverPrompt: handoverPrompt, settingsFiles: settingsFiles, executablePath: executablePath
        )
    }

    /// The setup script's line (see SpaceSetupScript), then `agentCommand`.
    func setupCommand(_ script: URL, in workspace: WorkspaceState, then agentCommand: String?) -> String {
        SpaceSetupScript.command(
            script: script.path, executable: Self.niruxExecutable, workspaceID: workspace.id, then: agentCommand
        )
    }

    func focusWorkspace(_ dir: VDir) {
        let delta = dir == .up ? -1 : 1
        let before = activeWorkspace
        guard workspaceStore.selectAdjacentWorkspace(delta: delta, drawn: drawnOrder) != nil else { return }
        if let workspace = activeWorkspace {
            if sidebar.squads.owners.contains(workspace.id) { workspace.isThreadFocused = true }
            if let member = sidebar.squads.keptMember(workspace.id),
               let index = workspace.columns.firstIndex(where: { $0.id == member.seat.columnID }) {
                workspace.columns[index].leaveAgent()
                workspace.focusedIndex = index
            }
        }
        // The card, if up, keeps through the relayout: its words change.
        workspaceSwitch.isAnnouncing = activeWorkspace !== before
        refreshAfterWorkspaceSelection(animated: true)
        workspaceSwitch.isAnnouncing = false
        if activeWorkspace !== before { announceWorkspaceSwitch() }
    }

    /// Shows workspace `index`; with `column`, that column focused, set as
    /// the workspace is chosen, in the same move.
    func switchToWorkspace(_ index: Int, column: Int? = nil, editorTakesKeyboard: Bool = true) {
        let space = activeProfileID
        guard workspaceStore.selectWorkspace(at: index) else { return }
        dismissPlace(restoreFocus: false)
        if let column, let workspace = activeWorkspace, workspace.columns.indices.contains(column) {
            workspace.focusedIndex = column
            // What its agent asks the user for is in the thread, where they answer; a dialog is in its terminal.
            workspace.isThreadFocused = squadQuestion(in: workspace)?.column === workspace.columns[column]
                && workspace.columns[column].pty?.dialogWaitsForKeys != true
        }
        // Into another space: its workspace shows at once, as when a close
        // changes the space, not slid in from the last space's place.
        refreshAfterWorkspaceSelection(animated: activeProfileID == space, editorTakesKeyboard: editorTakesKeyboard)
    }

    /// Focus a workspace by ID (notification click-through), optionally
    /// jumping straight to a specific column. Always flashes the target
    /// column's border: when the target is already focused, switching is
    /// a visual no-op and the click would otherwise feel dead.
    func focusWorkspace(id: String, column columnIndex: Int? = nil, editorTakesKeyboard: Bool = true) {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        // Whoever names a column wants what its terminal says.
        if let columnIndex { workspaces[index].columns[safe: columnIndex]?.leaveAgent() }
        switchToWorkspace(index, column: columnIndex, editorTakesKeyboard: editorTakesKeyboard)
        flashColumnBorder(workspaceIndex: index, columnIndex: columnIndex)
    }

    /// AgentHookCenter resolver: locate the column owning a NIRUX_AGENT_UUID
    /// and report whether the user is currently watching it. The app must be
    /// active: without that, a turn ending in the FOCUSED column while the
    /// user sits in another app would produce no dock bounce, no native
    /// notification and no badge — the exact regression the hooks replaced.
    func resolveAgentColumn(uuid: String) -> AgentHookCenter.Resolution? {
        for (wsIndex, workspace) in workspaces.enumerated() {
            guard let colIndex = workspace.columns.firstIndex(where: { $0.agentUUID == uuid }) else { continue }
            let isUserFocused = NSApp.isActive && place == nil && workspace.columns[colIndex].agentView == nil
                && colIndex == workspace.keyboardIndex
                && wsIndex == activeWSIndex
            return AgentHookCenter.Resolution(
                workspace: workspace,
                column: workspace.columns[colIndex],
                columnIndex: colIndex,
                isUserFocused: isUserFocused,
                approvalHold: approvalHold(
                    workspaceIndex: wsIndex, columnIndex: colIndex, listed: Set(visibleWorkspaceIndices)
                )
            )
        }
        return nil
    }

    /// `focusing`: false for a selection the user didn't make (a Lead's
    /// tool): the new workspace's terminal doesn't take the keyboard.
    func refreshAfterWorkspaceSelection(
        animated: Bool,
        editorTakesKeyboard: Bool = true,
        focusing: Bool = true,
        snapshot: ProcessSnapshot? = nil
    ) {
        quickSwitch.focusMoved()
        guard let workspace = activeWorkspace else {
            // An empty space: its view shows and takes the keyboard (see
            // EmptySpaceView).
            relayout(animated: animated)
            updateSidebar(snapshot: snapshot)
            if focusing { focusActiveTerminal(in: window) }
            return
        }
        workspace.notification = nil
        relayout(animated: animated)
        refreshGitContextNow(for: workspace)
        // Headers of a workspace off screen weren't refreshed: bring
        // them (and their agent usage) up to date now, not on the next
        // heartbeat. Also refreshes the sidebar.
        refreshMetadata(snapshot: snapshot)
        if focusing { focusActiveTerminal(in: window, editorTakesKeyboard: editorTakesKeyboard) }
    }

    func selectProfile(_ profileID: String) {
        activateProfile(profileID, crosses: false)
    }

    /// ⌥⌘1…⌥⌘9: the space at that place in the space picker, read off
    /// the list the menu shows, so the chord goes where its item says.
    func selectSpace(number: Int) {
        guard let profile = sidebar.lastProfiles[safe: number - 1] else { return }
        selectProfile(profile.id)
    }

    func focusSpace(_ dir: SpaceDir) {
        guard let profile = workspaceStore.selectAdjacentProfile(delta: dir == .previous ? -1 : 1) else { return }
        activateProfile(profile.id, crosses: true, profileAlreadySelected: true)
    }

    /// `crosses`: through depth (⌥⌘← ⌥⌘→, NiruxShellView+SpaceCrossing),
    /// while the interface may move; otherwise at once.
    private func activateProfile(_ profileID: String, crosses: Bool, profileAlreadySelected: Bool = false) {
        let previousProfileID = activeProfileID
        // The plan goes, a crossing on its way ends, and a pass under the
        // rail or the bar: what shows now, at rest, is what leaves.
        closeSpacePlan(going: nil, animated: false)
        endSpaceCrossing()
        endUnderGlass()
        endUnderBar()
        let leaving = crosses && agentLightsMayMove ? FrozenView.freeze(viewport) : nil
        guard profileAlreadySelected || workspaceStore.selectProfile(profileID) else { return }
        guard profileAlreadySelected || previousProfileID != activeProfileID else { return }
        withdrawStaleTeamOffer(activeSpaceID: activeProfileID)

        // An empty space (spaces persist) says what to do instead of
        // opening a workspace.
        let snapshot = ProcessSnapshot()
        refreshAfterWorkspaceSelection(animated: false, snapshot: snapshot)
        saveState(snapshot: snapshot)

        if let leaving { crossSpaces(leaving: leaving) }
    }

    func handleWorkspaceSidebarAction(_ action: WorkspaceSidebarAction, workspaceIndex: Int) {
        guard workspaces.indices.contains(workspaceIndex) else { return }
        let didChange: Bool
        switch action {
        case .sessionPullRequests:
            showSessionPullRequests(workspaces[workspaceIndex])
            return
        case .rename:
            showRenamePanel(workspaceIndex: workspaceIndex)
            return
        case .moveUp:
            didChange = moveAmongListed(workspaceIndex, delta: -1)
        case .moveDown:
            didChange = moveAmongListed(workspaceIndex, delta: 1)
        case .moveOutOfParent:
            didChange = workspaceStore.moveOutOfParent(at: workspaceIndex)
        case .markActive:
            // By identity: back among the active ones, it may take another
            // slot (its children follow it, see WorkspaceStore).
            let restored = workspaces[workspaceIndex]
            didChange = workspaceStore.setWorkspaceInactive(at: workspaceIndex, false)
            if didChange { workspaceStore.selectWorkspace(id: restored.id) }
        case .keepInTasks:
            workspaces[workspaceIndex].keptInTasksAt = Date().timeIntervalSince1970
            workspaces[workspaceIndex].lastFinish = nil
            didChange = true
        case .markInactive:
            let archived = workspaces[workspaceIndex]
            didChange = workspaceStore.setWorkspaceInactive(at: workspaceIndex, true)
            if didChange { dismissQuestions(in: archived) }
        case .close:
            requestCloseWorkspace(at: workspaceIndex)
            return
        case .turnOffLead:
            showSpaceSettings(profileID: workspaces[workspaceIndex].profileID, tab: .lead)
            return
        case .recoverLead(let recovery):
            requestLeadRecovery(recovery, in: workspaces[workspaceIndex])
            return
        case .restartLead:
            requestRestartLead(spaceID: workspaces[workspaceIndex].profileID)
            return
        case .editContext:
            showWorkspaceContextPanel(workspaceIndex: workspaceIndex)
            return
        case .addRuleToBrief:
            showAddRuleSheet(for: workspaces[workspaceIndex])
            return
        case .reviewBranch:
            openBranchReview(in: workspaces[workspaceIndex])
            return
        case .quotaDetails:
            showQuotaDetails(workspaces[workspaceIndex])
            return
        case .resumeWith:
            showResumeTask(workspaces[workspaceIndex])
            return
        case .setEffort(let effort):
            workspaces[workspaceIndex].effort = effort
            saveState()
            showToast("\(effort?.title ?? "Default") effort from this task’s next agent start.")
            return
        case .sendOnline:
            sendOnline(workspaces[workspaceIndex])
            return
        case .resumeHere:
            resumeHere(workspaces[workspaceIndex])
            return
        case .promoteToLead:
            requestLeadPromotion(of: workspaces[workspaceIndex])
            return
        case .promoteToResident:
            requestResidentPromotion(of: workspaces[workspaceIndex])
            return
        case .demoteResident:
            demoteResident(workspaces[workspaceIndex])
            return
        case .whatItKnows:
            showWhatItKnows(workspaces[workspaceIndex])
            return
        case .continueWithOtherAgent(let offer):
            takeQuotaHandoff(offer, of: workspaces[workspaceIndex])
            return
        case .wakeNow:
            wakeNow(workspaces[workspaceIndex])
            return
        case .cancelWake:
            cancelWake(of: workspaces[workspaceIndex])
            return
        case .keepAnEye:
            requestWatch(for: workspaces[workspaceIndex])
            return
        case .stopKeepingAnEye:
            stopKeepingAnEye(workspaces[workspaceIndex])
            return
        case .allowQuestion(let id), .declineQuestion(let id), .withdrawQuestion(let id):
            // The question the user saw, not one asked since.
            let asker = workspaces[workspaceIndex]
            guard asker.asking?.id == id else { return }
            switch action {
            case .allowQuestion: allowQuestion(of: asker)
            case .declineQuestion: declineQuestion(of: asker)
            default: withdrawQuestion(of: asker)
            }
            return
        case .stopLettingAsk(let answererID):
            stopLettingAsk(workspaces[workspaceIndex], answererID: answererID)
            return
        case .startWaitingTask:
            startWaitingTask(workspaces[workspaceIndex], call: nil)
            return
        case .newSubtask:
            showNewSubtaskPanel(under: workspaces[workspaceIndex])
            return
        case .closeColumn(let columnIndex):
            closeColumn(workspaceIndex: workspaceIndex, columnIndex: columnIndex)
            return
        case .cleanUpWorktree:
            requestWorktreeCleanup(workspaceIndex: workspaceIndex)
            return
        case .seeChanges:
            openChangesInEditor(for: workspaces[workspaceIndex])
            return
        case .askWhyCIFailed:
            askAgentWhyCIFailed(workspaces[workspaceIndex])
            return
        case .rerunFailedCI:
            confirmRerunFailedCI(workspaces[workspaceIndex])
            return
        case .keepInProject:
            keepInProject(workspaces[workspaceIndex])
            return
        case .discardTask:
            discardTask(workspaces[workspaceIndex])
            return
        }
        guard didChange else { return }
        refreshAfterWorkspaceMutation()
        if case .markActive = action, let restored = activeWorkspace {
            refreshGitContextNow(for: restored)
            refreshPRInfo(for: [restored])
        }
    }

    /// `list`, the store's indices, as the sidebar draws them: the tasks under a folded Finished left out, an
    /// unfolded one's after the other tasks, before the archived ones.
    func drawnOrder(_ list: [Int]) -> [Int] {
        let visible = listedOrder(list, unfolded: sidebar.showsFinished)
        guard !sidebar.squads.owners.isEmpty else { return visible }
        let leads = visible.filter { workspaces[$0].isLead }
        let others = visible.filter { !workspaces[$0].isLead }
        let byID = Dictionary(others.map { (workspaces[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        return leads + sidebar.squads.ordered(others.map { workspaces[$0].id }, keeping: activeWorkspace?.id).compactMap { byID[$0] }
    }

    private func listedOrder(_ list: [Int], unfolded: Bool) -> [Int] {
        let finished = sidebar.finishedIDs
        guard !finished.isEmpty else { return list }
        let isApart = { (index: Int) in finished.contains(self.workspaces[index].id) }
        let others = list.filter { !isApart($0) }
        guard unfolded else { return others }
        let end = others.firstIndex { workspaces[$0].isInactive } ?? others.endIndex
        return Array(others[..<end]) + list.filter(isApart) + Array(others[end...])
    }

    /// Finished lists its tasks apart: Move Up and Down step among the tasks of the list it is in.
    private func moveAmongListed(_ workspaceIndex: Int, delta: Int) -> Bool {
        let finished = sidebar.finishedIDs
        let isFinished = finished.contains(workspaces[workspaceIndex].id)
        let isSquad = sidebar.squads.owners.contains(workspaces[workspaceIndex].id)
        return workspaceStore.moveWorkspace(at: workspaceIndex, delta: delta) {
            finished.contains($0.id) == isFinished && self.sidebar.squads.owners.contains($0.id) == isSquad
        }
    }

    /// Drop handler for sidebar drag-reorder: move the workspace to an
    /// absolute position within its active/inactive group, then run the
    /// same refresh dance as the context-menu moves.
    func handleWorkspaceReorder(workspaceIndex: Int, targetPosition: Int) {
        guard workspaces.indices.contains(workspaceIndex),
              workspaceStore.moveWorkspace(at: workspaceIndex, toPosition: targetPosition)
        else {
            // Stale or no-op drop — repaint so the sidebar leaves drag state.
            updateSidebar()
            return
        }
        refreshAfterWorkspaceMutation()
    }

    /// `refocusing`: false for a change the user didn't make (a Lead's
    /// tool), which leaves the keyboard where it is.
    func refreshAfterWorkspaceMutation(refocusing: Bool = true) {
        relayout(animated: true)
        updateSidebar()
        if refocusing { focusActiveTerminal(in: window) }
        saveState()
    }

    // MARK: - Sidebar toggle

    func toggleSidebar() {
        let expanding = !isSidebarExpanded
        sidebarFold.choose(expanding)
        sidebarToggleGeneration += 1
        let generation = sidebarToggleGeneration
        saveState()

        guard expanding else {
            sidebar.isExpanded = false
            relayout(animated: agentLightsMayMove)
            return
        }
        refreshOnboardingChecklist()
        setSidebarMotion(agentLightsMayMove)
        sidebar.fadeOutRail(afterCommit: sideEffects.afterCommit) { [weak self] in
            guard let self, sidebarToggleGeneration == generation, isSidebarExpanded else { return }
            let moves = sidebar.isRailHidden && agentLightsMayMove
            relayout(animated: moves)
            guard moves else {
                sidebar.isExpanded = true
                return
            }
            sideEffects.afterCommit(Self.chromeDuration) { [weak self] in
                guard let self, sidebarToggleGeneration == generation, isSidebarExpanded else { return }
                sidebar.isExpanded = true
            }
        }
    }

    func setSidebarMotion(_ moves: Bool) {
        guard sidebar.animates != moves else { return }
        sidebar.animates = moves
        // The rail stays hidden through both the fade and the widening.
        guard !moves, isSidebarExpanded, sidebar.isRailHidden else { return }
        sidebarToggleGeneration += 1
        relayout(animated: false)
        sidebar.isExpanded = true
    }

    // MARK: - Layout Helpers

    struct StripLayout {
        let viewportW, totalH, rowH, targetY: CGFloat
        let animated: Bool
    }

    struct ChromeFrames {
        let sidebar, divider, viewport: NSRect
        let glowLeft, glowRight, glowTop, glowBottom: NSRect
        let indicator, statusBar: NSRect
    }

    /// The sidebar folding or unfolding, its divider fading.
    static let chromeDuration: CFTimeInterval = 0.2

    func applyChromeLayout(_ frames: ChromeFrames, animated: Bool) {
        if animated {
            let pairs: [(NSView, NSRect)] = [
                (sidebar, frames.sidebar),
                (divider, frames.divider),
                (viewport, frames.viewport),
                (edgeGlowLeft, frames.glowLeft),
                (edgeGlowRight, frames.glowRight),
                (edgeGlowTop, frames.glowTop),
                (edgeGlowBottom, frames.glowBottom),
                (columnIndicator, frames.indicator)
            ]
            if pairs.contains(where: { $0.0.frame != $0.1 }) {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = Self.chromeDuration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    for (view, target) in pairs where view.frame != target {
                        view.animator().frame = target
                    }
                }
            }
        } else {
            if sidebar.frame != frames.sidebar { sidebar.frame = frames.sidebar }
            if divider.frame != frames.divider { divider.frame = frames.divider }
            if viewport.frame != frames.viewport { viewport.frame = frames.viewport }
            if edgeGlowLeft.frame != frames.glowLeft { edgeGlowLeft.frame = frames.glowLeft }
            if edgeGlowRight.frame != frames.glowRight { edgeGlowRight.frame = frames.glowRight }
            if edgeGlowTop.frame != frames.glowTop { edgeGlowTop.frame = frames.glowTop }
            if edgeGlowBottom.frame != frames.glowBottom { edgeGlowBottom.frame = frames.glowBottom }
            if columnIndicator.frame != frames.indicator { columnIndicator.frame = frames.indicator }
        }
        let handleHidden = !isSidebarExpanded
        if sidebarResizeHandle.isHidden != handleHidden { sidebarResizeHandle.isHidden = handleHidden }
        let handleFrame = frames.divider.insetBy(dx: -3, dy: 0)
        if sidebarResizeHandle.frame != handleFrame { sidebarResizeHandle.frame = handleFrame }
        if statusBar.frame != frames.statusBar { statusBar.frame = frames.statusBar }
    }

    /// Set the frame of each workspace container and of the strip that
    /// holds them. Off screen, a workspace whose terminals all sleep, and
    /// that holds nothing else, stays hidden: AppKit skips its constraint
    /// layout and tracking areas at each display cycle.
    private func applyWorkspaceFrames(_ layout: StripLayout, visible: [Int], leaving: WorkspaceState?) {
        let stripFrame = NSRect(x: 0, y: layout.targetY, width: layout.viewportW, height: layout.totalH)
        if verticalStrip.frame != stripFrame { verticalStrip.frame = stripFrame }
        let visibleSet = Set(visible)
        let active = activeWorkspace
        let floorLeavingID = workspaceSwitch.floors?.leaving
        for (index, workspace) in workspaces.enumerated() {
            let sleeps = workspace !== active && workspace !== leaving && workspace.id != floorLeavingID
                && workspace.columns.allSatisfy { $0.pty != nil && !$0.isShellStartScheduled }
            let hidden = !visibleSet.contains(index) || sleeps
            if workspace.containerView.isHidden != hidden {
                workspace.containerView.isHidden = hidden
            }
        }
        for (position, index) in visible.enumerated() {
            let workspace = workspaces[index]
            let wsY = layout.totalH - CGFloat(position + 1) * layout.rowH
            let target = NSRect(x: 0, y: wsY, width: layout.viewportW, height: layout.rowH)
            if workspace.containerView.frame != target {
                workspace.containerView.frame = target
            }
        }
    }

    /// Only the space on screen is laid out, and its hidden workspaces not
    /// before its next layout. A terminal whose shell starts in a workspace
    /// not on screen (a task its Lead started in another space, an agent
    /// resumed after a relaunch) would get no surface: what it prints would
    /// wait unparsed, its PTY stay 80x24 and its terminal queries go
    /// unanswered. As its shell starts it gets the size it will have on screen, and
    /// keeps its surface when shown; it draws nothing meanwhile (see
    /// `syncTerminalOcclusion`). Only that column: a hidden workspace's
    /// browsers and editors don't render off screen.
    func sizeTerminalOffScreen(_ column: ColumnState, in workspace: WorkspaceState) {
        guard workspace !== activeWorkspace, !workspace.isClosing, column.terminalView != nil else { return }
        let viewport = workspaceViewportSize
        guard viewport.width > 0, viewport.height > 0 else { return }
        let size = workspace.size(of: column, viewportWidth: workspace.rowWidth(in: viewport.width), height: viewport.height)
        // Built hidden, whatever layout ran last.
        column.terminalView?.setSurfaceVisible(false)
        column.view.frame = NSRect(origin: column.view.frame.origin, size: size)
        column.layoutWithHeader(width: size.width, height: size.height)
    }

    /// In another space than the one on screen, and not closing.
    private func isOffScreen(_ workspace: WorkspaceState) -> Bool {
        workspace.profileID != activeProfileID && !workspace.isClosing
    }

    /// The viewport changed size (window, sidebar, status bar): hidden
    /// terminals that have a size take the new one, so their PTYs follow
    /// as they would on screen.
    private func resizeTerminalsOffScreen(to size: NSSize) {
        guard size != offScreenViewportSize else { return }
        offScreenViewportSize = size
        for workspace in workspaces where isOffScreen(workspace) {
            for column in workspace.columns where column.terminalView != nil && !column.view.frame.isEmpty {
                sizeTerminalOffScreen(column, in: workspace)
            }
        }
    }

    /// Displays woke: a hidden terminal whose shell runs without a surface
    /// (its build failed) gets its size again, which builds one.
    func retryTerminalSurfacesOffScreen() {
        for workspace in workspaces {
            for column in workspace.columns where column.isShellStartScheduled && !column.hasSurface {
                sizeTerminalOffScreen(column, in: workspace)
            }
        }
    }

    func layoutWorkspaceStrip(_ layout: StripLayout) {
        let viewportW = layout.viewportW
        let rowH = layout.rowH
        let animated = layout.animated

        let leaving = workspaceOnScreenBeforeLayout()
        let visible = visibleWorkspaceIndices
        let targetSize = NSSize(width: viewportW, height: rowH)
        let sizeChanged = targetSize != lastVisibleStripSize
        lastVisibleStripSize = targetSize
        applyWorkspaceFrames(layout, visible: visible, leaving: leaving)
        // Only the workspace on screen glides its cards; off-screen workspaces
        // only lay out when leaving screen, when the viewport resized, or when
        // a live shell still needs an initial surface size.
        let glides = animated && agentLightsMayMove
        let active = activeWorkspace
        for index in visible {
            let workspace = workspaces[index]
            let isActive = workspace === active
            let needsLayout = isActive
                || workspace === leaving
                || (sizeChanged && workspace.columns.contains { $0.isShellStartScheduled || !$0.view.frame.isEmpty })
                || workspace.columns.contains { $0.isShellStartScheduled && !$0.hasSurface }
            guard needsLayout else { continue }
            // One arriving may not have been laid out since it changed: in
            // place at once, as if it had.
            let arrives = isActive && leaving != nil && workspace !== leaving
            workspace.layoutAndScroll(
                viewportWidth: viewportW, height: rowH, animated: animated && !arrives, glides: glides && isActive && !arrives
            )
        }
        resizeTerminalsOffScreen(to: NSSize(width: viewportW, height: rowH))
        // The workspace chosen comes on screen as a floor, when it changed.
        playWorkspaceSwitch(leaving: leaving, animated: animated)

        // The focus moving within the workspace that was on screen lifts
        // its cards over a moment; one arriving or leaving changes at once,
        // under its floors.
        let lifting = agentLightsMayMove ? leaving : nil
        for workspace in workspaces {
            applyCardEdges(workspace, animated: workspace === lifting && workspace === activeWorkspace)
        }
    }

    /// Each card's edge and height: the focused column of the workspace on
    /// screen in the accent and a level higher; a hairline on the others;
    /// and the header icon. `animated`: the shadows pass to their level
    /// over a moment. The agents' lights lie over the columns, in views of
    /// their own (NiruxShellView+AgentLights).
    /// A card whose focus didn't change is left as it is: every relayout
    /// passes here for every workspace.
    func applyCardEdges(_ workspace: WorkspaceState, animated: Bool) {
        let isOnScreen = workspace === activeWorkspace
        let accent = Theme.Color.accent.withAlphaComponent(0.7).cgColor
        for (index, col) in workspace.columns.enumerated() {
            guard let layer = col.view.layer else { continue }
            let isFocus = isOnScreen && index == workspace.keyboardIndex
            col.setHeaderFocused(isFocus)
            let width = isFocus ? EdgeGlowView.focusRingWidth : 1
            let color = isFocus ? accent : Theme.Color.line.cgColor
            if layer.borderWidth != width { layer.borderWidth = width }
            if layer.borderColor != color { layer.borderColor = color }
            col.shadow?.show(col.isDragged ? .floating : isFocus ? .focusedColumn : .column, animated: animated)
        }
        workspace.thread?.isFocused = isOnScreen && workspace.isThreadFocused
    }
}
