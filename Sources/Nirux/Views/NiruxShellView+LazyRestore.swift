import AppKit

// MARK: - Restored agents that resume on demand

/// A restored layout brings its agent columns back without their agents
/// (see `DeferredAgentLaunch`). Each agent starts once its column has
/// stayed a moment in the workspace on screen (its focus included), when
/// the user clicks Resume on its column or its sidebar row, or with Resume
/// All Agents. Settings can start them all with the window instead, as
/// before. An agent the user keeps starts with the window, but where
/// `resumeAfterLaunch` leaves it at rest.
extension NiruxShellView {
    static func currentAgentResumeOnLaunch() -> AgentResumeOnLaunch {
        Persistence.load()?.settings?.agentResumeOnLaunch ?? .defaultValue
    }

    /// Agent columns, in every space, whose agent hasn't started yet.
    var deferredAgentCount: Int {
        workspaces.reduce(0) { count, workspace in count + workspace.columns.filter(\.isAwaitingResume).count }
    }

    func needsCodexModeConfirmation(_ column: ColumnState, in workspace: WorkspaceState) -> Bool {
        if case .codex(_, nil, _)? = column.deferredAgent?.launch { return workspace.startedOutsideNirux }
        return false
    }

    /// The columns of a kept task whose turn Nirux's quit cut, at rest until
    /// `goOn` resumes them (`DeferredAgentLaunch.goesOn`).
    func cutColumns(of task: WorkspaceState) -> [ColumnState] {
        guard task.isResident, !task.isClosing, !task.isInactive else { return [] }
        return task.columns.filter { $0.deferredAgent?.goesOn == true && !needsCodexModeConfirmation($0, in: task) }
    }

    /// Start a column's deferred agent with the flags it ran with, in the
    /// directory it ran in. False when it has none (already resumed).
    /// `liveSessions` and `settingsFiles` (`claudeSpaceSettingsFiles`), when
    /// the caller resumes several.
    @discardableResult
    func resumeDeferredAgent(
        _ column: ColumnState, in workspace: WorkspaceState, liveSessions: [String]? = nil, settingsFiles: [String: String]? = nil,
        store: MissionStore = .shared
    ) -> Bool {
        guard workspace.columns.contains(where: { $0 === column }), var launch = column.deferredAgent?.launch else { return false }
        if case .codex(let resume, nil, let model) = launch {
            let destination = codexLaunchForConfirmation(in: workspace.profileID)
            var mode = destination.mode
            if workspace.startedOutsideNirux {
                let alert = NSAlert()
                alert.messageText = "Resume Codex in \(NiruxURLRequest.displaySafe(destination.spaceName))?"
                alert.informativeText = "This external task has no saved launch mode.\n" + NiruxURLRequest.displaySafe(column.launchDirectory ?? workspace.cwd)
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
                alert.addButton(withTitle: destination.mode.displayName)
                if destination.mode != .default { alert.addButton(withTitle: CodexLaunchMode.default.displayName) }
                switch runModal(alert) {
                case .alertSecondButtonReturn: break
                case .alertThirdButtonReturn: mode = .default
                default: return false
                }
                guard workspace.profileID == destination.spaceID, !workspace.isClosing, workspace.columns.contains(where: { $0 === column })
                else { return false }
            }
            launch = .codex(resume: resume, mode: mode, model: model)
            column.restoredColumn?.codexLaunchMode = mode
        }
        launch = launch.openingElsewhere(liveSessions ?? Self.liveSessionIDs(in: workspaces))
        if launch.sessionID != nil, launch.agent == .codex || launch.agent == .agy,
           let missionID = workspace.missionID, let uuid = column.agentUUID,
           !store.prepareAnswersForResume(missionID: missionID, agentUUID: uuid) { return false }
        guard column.takeDeferredAgent() != nil else { return false }
        refreshLaunch(of: column, in: workspace)
        let command = resumeLaunchCommand(launch, in: workspace, column: column, settingsFiles: settingsFiles)
        sideEffects.startRestoredAgent(column, command, launch)
        scheduleMetadataRefresh()
        return true
    }

    /// Use the space's current environment for a resume or restart. If the
    /// column's directory has disappeared, launch in the workspace directory.
    func refreshLaunch(of column: ColumnState, in workspace: WorkspaceState) {
        guard let agentUUID = column.agentUUID else { return }
        column.setLaunch(
            directory: column.launchDirectory.flatMap(Self.existingDirectory) ?? workspace.cwd,
            environment: workspace.terminalEnvironment(agentUUID: agentUUID)
        )
    }

    /// How long a column stays on screen before its agent resumes on its
    /// own: moving through workspaces (⌘↓ ⌘↓ ⌘↓) must not start the agents
    /// of every workspace on the way.
    static let onScreenResumeDelay: TimeInterval = 0.4

    /// The agents the workspace on screen shows resume once they have
    /// stayed there `onScreenResumeDelay`. A layout (what is on screen may
    /// have changed) starts the wait again; the metadata refresh, which a
    /// working agent's title spinner runs several times a second, only
    /// makes sure one is on its way.
    func scheduleDeferredAgentsOnScreen(restartingWait: Bool = true) {
        guard restartingWait || !isOnScreenResumeScheduled, deferredColumnsOnScreen() != nil else { return }
        NSObject.cancelPreviousPerformRequests(
            withTarget: self, selector: #selector(resumeDeferredAgentsOnScreen), object: nil
        )
        perform(#selector(resumeDeferredAgentsOnScreen), with: nil, afterDelay: Self.onScreenResumeDelay)
        isOnScreenResumeScheduled = true
    }

    /// The deferred agents the workspace on screen shows resume.
    @objc func resumeDeferredAgentsOnScreen() {
        isOnScreenResumeScheduled = false
        guard let (workspace, columns) = deferredColumnsOnScreen() else { return }
        let liveSessions = Self.liveSessionIDs(in: workspaces)
        let settingsFiles = claudeSpaceSettingsFiles(for: [workspace])
        for column in columns {
            resumeDeferredAgent(column, in: workspace, liveSessions: liveSessions, settingsFiles: settingsFiles)
        }
    }

    /// The waiting columns the workspace on screen shows, its focused one
    /// first; nil for none. Only the active workspace counts. A kept agent's
    /// cut turn waits for `goOn`, which tells it to go on.
    private func deferredColumnsOnScreen() -> (workspace: WorkspaceState, columns: [ColumnState])? {
        guard let workspace = activeWorkspace, workspace.columns.contains(where: \.isAwaitingResume) else { return nil }
        let focused = workspace.focusedIndex
        let cut = cutColumns(of: workspace)
        let columns = ([focused] + workspace.columns.indices.filter { $0 != focused }).compactMap { index -> ColumnState? in
            guard let column = workspace.columns[safe: index], column.isAwaitingResume, !cut.contains(where: { $0 === column }),
                  !needsCodexModeConfirmation(column, in: workspace) else { return nil }
            return index == focused || workspace.showsColumn(at: index) ? column : nil
        }
        return columns.isEmpty ? nil : (workspace, columns)
    }

    /// Below this, the part of a column in the viewport is an edge sliver
    /// that doesn't show the agent.
    static let minimumShownColumnWidth: CGFloat = 120

    /// Whether a column laid out at `left` shows: enough of it, or all of a
    /// narrower one, is inside the viewport.
    static func showsColumn(left: CGFloat, width: CGFloat, cameraX: CGFloat, viewportWidth: CGFloat) -> Bool {
        let shown = min(left + width, cameraX + viewportWidth) - max(left, cameraX)
        return width > 0 && shown >= min(width, minimumShownColumnWidth)
    }

    func wireDeferredAgentResume() {
        sidebar.onDeferredAgentResume = { [weak self] wsIndex, colIndex, columnID in
            self?.noteCatchUpTaskAnswered(workspaceIndex: wsIndex)
            self?.resumeDeferredAgent(workspaceIndex: wsIndex, columnIndex: colIndex, columnID: columnID)
        }
    }

    /// Resume All Sessions (palette, Workspaces menu): a cut turn goes on,
    /// as the user's Wake Now lets it. True when one started.
    @discardableResult
    func resumeAllDeferredAgents() -> Bool {
        let now = Date().timeIntervalSince1970
        let went = workspaces.reduce(false) { goOn($1, byUser: true, now: now) || $0 }
        return resumeDeferredAgents { column, workspace in !cutColumns(of: workspace).contains { $0 === column } } || went
    }

    /// At launch: every deferred agent with "All at once"; after an unclean
    /// exit, also the agents `RelaunchResume` names in the spaces whose
    /// switch is on, and, either way, those last seen mid-turn are told once
    /// to go on: a Lead notice for the resumed session, handed to its waiter
    /// hook, else typed once its prompt is free, never over a draft. An
    /// agent the user keeps starts in its conversation, after their Quit
    /// too, whatever its space's switch, but not one that waited on them,
    /// which a message that waits for it resumes only when it answers its
    /// own question: its question stays on its row until they open it. Its
    /// cut turn goes on as a wake does (`goOn`), "All at once" or not.
    @discardableResult
    func resumeAfterLaunch(
        all: Bool, afterUncleanExit: Bool, store: MissionStore = .shared, now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        let liveSessions = Self.liveSessionIDs(in: workspaces)
        let pending = (afterUncleanExit || workspaces.contains(where: \.isResident)) && store.ensureLoaded()
            ? deliveriesWaitingAfterRelaunch(store: store, liveSessions: liveSessions, now: now) : []
        let waiting = RelaunchResume.waitingAgents(pending).union(prFollowUpCenter.asks.map(\.agentUUID))
        let squadRecipients = Set(workspaces.flatMap { owner in
            (owner.squad?.expecting ?? []).compactMap { uuid in
                owner.squad?.member(uuid).flatMap { member -> UUID? in
                    guard let target = squadRecipient(member, in: owner),
                          matchesSquadConversation(member, column: target.column, foreground: nil) else { return nil }
                    return target.column.id
                }
            }
        })
        let answered = RelaunchResume.waitingAgents(pending.filter { $0.event.kind == .response })
        var spaceResumes: [String: Bool] = [:]
        var continuing: [(column: ColumnState, notice: LeadNotice)] = []
        let resumed = resumeDeferredAgents(liveSessions: liveSessions, store: store) { column, workspace in
            var recipients = waiting
            if squadRecipients.contains(column.id), let uuid = column.agentUUID { recipients.insert(uuid) }
            if workspace.isResident {
                let deferred = column.deferredAgent
                // One archived or on Nirux Cloud rests, and so does one whose conversation Nirux can't name or
                // another terminal runs.
                let launch = deferred?.launch
                let ownsConversation = launch.map { $0.sessionID != nil && $0.openingElsewhere(liveSessions) == $0 } == true
                let resumable = ownsConversation && !workspace.isInactive && !cloudHolds(workspace)
                // An answer to its own Mission question resumes one that asked the user too.
                let messageWaits = (deferred?.asked == nil || column.agentUUID.map(answered.contains) == true)
                    && resumable && column.agentUUID.map(recipients.contains) == true
                // Its cut turn goes on with the message that resumes it.
                if messageWaits, deferred?.goesOn == true, let notice = Self.continueNotice(for: column, in: workspace, now: now) {
                    continuing.append((column, notice))
                }
                // One that waited on the user (its question or dialog kept) waits for them.
                return messageWaits || ((all || resumable) && deferred?.asked == nil && !cutColumns(of: workspace).contains { $0 === column })
            }
            let resumesWork = afterUncleanExit && (spaceResumes[workspace.profileID] ?? {
                let value = SpaceDefaultsStore.defaults(forSpace: workspace.profileID).resumesWorkOnRelaunch
                spaceResumes[workspace.profileID] = value
                return value
            }())
            // A squad member's ended turn waits for the others; only what it asked waits for the user.
            let isBetweenTurns = workspace.squad != nil && column.deferredAgent?.lastStatus == .needsAttention && column.deferredAgent?.asked == nil
            let candidate = RelaunchResume.Candidate(
                agentUUID: column.agentUUID, lastStatus: isBetweenTurns ? .idle : column.deferredAgent?.lastStatus,
                isLead: workspace.isLead && column.agentUUID != nil && column.agentUUID == workspace.leadAgentUUID
            )
            let resumes = all || (resumesWork && RelaunchResume.resumes(candidate, messageWaitsFor: recipients))
            if resumes, resumesWork, RelaunchResume.continues(candidate), let notice = Self.continueNotice(for: column, in: workspace, now: now) {
                continuing.append((column, notice))
            }
            return resumes
        }
        // Told once it resumed: one that couldn't rests, its cut turn still to go on.
        let went = continuing.filter { !$0.column.isAwaitingResume }.map(\.notice)
        pendingLeadNotices += went
        if !went.isEmpty { typeLeadNotices() }
        return resumed
    }

    /// Told once to go on, in the conversation its column resumes: the
    /// turn the quit cut. Read before the column resumes.
    static func continueNotice(for column: ColumnState, in workspace: WorkspaceState, now: TimeInterval) -> LeadNotice? {
        guard let agentUUID = column.agentUUID else { return nil }
        var notice = LeadNotice(
            workspaceID: workspace.id, agentUUID: agentUUID, text: "\(MissionPromptText.prefix) \(RelaunchResume.continueText)", queuedAt: now
        )
        notice.forSessionID = column.deferredAgent?.launch.sessionID
        return notice
    }

    private func deliveriesWaitingAfterRelaunch(store: MissionStore, liveSessions: [String], now: TimeInterval) -> [MissionStore.AcceptedEvent] {
        let handoffs = Self.currentMissionHandoffsEnabled()
        let pending = store.pendingPromptDeliveries(now: now, includingBlockingAnswers: true).filter { delivery in
            let mission = delivery.mission
            guard delivery.event.kind == .response, mission.childAgent == .codex || mission.childAgent == .agy else { return true }
            guard mission.isCarried(handoffsEnabled: handoffs), let end = missionEnd(mission, parent: false),
                  end.workspace.missionID == mission.id, !end.workspace.isClosing, !end.workspace.isInactive,
                  let launch = end.column?.deferredAgent?.launch, launch.agent == mission.childAgent else { return false }
            return launch.sessionID != nil && launch.openingElsewhere(liveSessions) == launch
        }
        return pending
    }

    /// What a Mission message did to the agent it is for, one resting since
    /// Nirux restarted.
    enum RestingRecipient: Equatable {
        case resumed(CodingAgent)
        /// Left at rest, and why, in its sender's words.
        case rests(CodingAgent, because: String)
    }

    /// A tell or an answer for a task's agent resting since Nirux restarted
    /// resumes that agent alone, in its conversation, as its row's Resume
    /// does (12 agents take tens of GB): `RelaunchResume`'s "one a Mission
    /// message waits for", for messages that come later. Not in an archived
    /// task, nor in a space whose "Resume work after a relaunch" is off, nor
    /// when Resume would ask the user or might open another conversation.
    /// An agent the user keeps has no Resume on its row: its space's switch
    /// doesn't hold it, and its sub-task's question or result resumes it too.
    /// Nil for an agent that doesn't rest.
    @discardableResult
    func resumeRestingRecipient(of delivery: MissionStore.AcceptedEvent) -> RestingRecipient? {
        let toParent = Self.goesToParent(delivery.event)
        // One from before this launch (replayed at start) is RelaunchResume's to weigh.
        guard delivery.event.timestamp >= ProcessInstance.running(pid: getpid())?.startedAt ?? 0,
              let end = missionEnd(delivery.mission, parent: toParent), !toParent || end.workspace.isResident, let column = end.column
        else { return nil }
        return resumeResting(column, in: end.workspace, forAnswer: delivery.event.kind == .response)
    }

    /// The same for `column`'s agent, whatever message it is for (a squad's mail).
    func resumeResting(_ column: ColumnState, in workspace: WorkspaceState, forAnswer: Bool = false) -> RestingRecipient? {
        guard !workspace.isClosing, !resumingTasks.contains(workspace.id), let launch = column.deferredAgent?.launch else { return nil }
        let rests = { (why: String) in RestingRecipient.rests(launch.agent, because: why) }
        if workspace.isInactive { return rests("its task is archived") }
        // One that asked the user waits for them, but for the answer to its own Mission question.
        if workspace.isResident, column.deferredAgent?.asked != nil, !forAnswer { return rests("it waits on the user's answer") }
        guard workspace.isResident || SpaceDefaultsStore.defaults(forSpace: workspace.profileID).resumesWorkOnRelaunch else {
            return rests("“Resume work after a relaunch” is off in its space")
        }
        if needsCodexModeConfirmation(column, in: workspace) { return rests("its launch mode is the user's to choose") }
        guard launch.sessionID != nil else { return rests("Nirux has no record of its conversation, so Resume could open another") }
        let liveSessions = Self.liveSessionIDs(in: workspaces)
        guard launch.openingElsewhere(liveSessions) == launch else { return rests("another terminal runs its conversation") }
        let goesOn = column.deferredAgent?.goesOn == true ? Self.continueNotice(for: column, in: workspace, now: Date().timeIntervalSince1970) : nil
        guard resumeDeferredAgent(column, in: workspace, liveSessions: liveSessions) else {
            return rests("Nirux couldn’t prepare the Mission’s answers for its resumed prompt")
        }
        // Its cut turn goes on with the message.
        if let goesOn {
            pendingLeadNotices.append(goesOn)
            typeLeadNotices()
        }
        updateSidebar()
        return .resumed(launch.agent)
    }

    /// The sentence a sender's answer starts with.
    static func restingText(_ resting: RestingRecipient, title: String) -> String {
        switch resting {
        case .resumed(let agent):
            "“\(title)”’s \(agent.productName) was resting since Nirux restarted: Nirux resumed it in its conversation. "
        case .rests(let agent, let why):
            "“\(title)”’s \(agent.productName) rests since Nirux restarted, and Nirux leaves it so (\(why)): "
                + "the user resumes it from its row. "
        }
    }

    /// The deferred agents `include` takes, but a Codex whose launch mode
    /// would ask first.
    private func resumeDeferredAgents(
        liveSessions: [String]? = nil, store: MissionStore = .shared, where include: (ColumnState, WorkspaceState) -> Bool
    ) -> Bool {
        var resumed = false
        let liveSessions = liveSessions ?? Self.liveSessionIDs(in: workspaces)
        let settingsFiles = claudeSpaceSettingsFiles(for: workspaces.filter { $0.columns.contains(where: \.isAwaitingResume) })
        for workspace in workspaces {
            for column in workspace.columns where column.isAwaitingResume && !needsCodexModeConfirmation(column, in: workspace)
                && include(column, workspace) {
                resumed = resumeDeferredAgent(column, in: workspace, liveSessions: liveSessions, settingsFiles: settingsFiles, store: store) || resumed
            }
        }
        if resumed { updateSidebar() }
        return resumed
    }

    /// Resume clicked on a sidebar row, aimed at the column `columnID`: it
    /// starts where it is, the workspace on screen stays.
    func resumeDeferredAgent(workspaceIndex: Int, columnIndex: Int, columnID: UUID) {
        guard let workspace = workspaces[safe: workspaceIndex],
              let column = workspace.columns[safe: columnIndex], column.id == columnID,
              resumeDeferredAgent(column, in: workspace) else {
            NSSound.beep()
            return
        }
        updateSidebar()
    }

    /// The sessions columns run now, as far as their agents' launch lines
    /// (in front, stopped with ^Z or under a wrapper) or the agent in
    /// front's own reports tell: a session resumed there while a column
    /// waited is theirs. A waiting column runs nothing.
    static func liveSessionIDs(in workspaces: [WorkspaceState]) -> [String] {
        agentSessionHolders(in: workspaces, snapshot: ProcessSnapshot()).flatMap(\.liveText)
    }

    /// What a column row shows of an agent that hasn't resumed.
    func sidebarDeferredAgent(of column: ColumnState, in workspace: WorkspaceState) -> SidebarDeferredAgent? {
        column.deferredAgent.map {
            SidebarDeferredAgent(
                agent: $0.launch.agent, summary: $0.summary, columnID: column.id, asked: $0.asked,
                choosesMode: needsCodexModeConfirmation(column, in: workspace), goesOn: $0.goesOn
            )
        }
    }
}
