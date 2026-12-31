import AppKit

// MARK: - Stuck agents: long waits, failed turns, mid-turn exits, silent turns

extension NiruxShellView {
    /// Minutes a dialog may wait on the user before its agent reads as
    /// stuck, until Settings says otherwise.
    static let defaultStuckAgentMinutes = 10
    /// What Settings offers; 0 turns the check off.
    static let stuckAgentMinuteChoices = [0, 5, 10, 15, 30, 60]

    static func currentStuckAgentMinutes() -> Int {
        Persistence.load()?.settings?.stuckAgentMinutes ?? defaultStuckAgentMinutes
    }

    static func stuckWaitThreshold(minutes: Int) -> TimeInterval? {
        minutes > 0 ? TimeInterval(minutes) * 60 : nil
    }

    static func currentCirclingHintEnabled() -> Bool {
        PersistedSettings.effective(Persistence.load()?.settings).agentCirclingHint
    }

    /// One column on a status refresh: follow its foreground agent, send
    /// the alert a stuck state owes (once), and show or take down the
    /// notice of an agent that died mid-turn. The alert (the in-app flag,
    /// the Dock badge, the system banner) is not for the column on screen
    /// while Nirux is in front: it stays owed, and goes out once the
    /// column or Nirux leaves the front with the agent still stuck.
    func refreshStuckAgent(
        _ column: ColumnState,
        in workspace: WorkspaceState,
        foregroundProcess: ForegroundProcess?,
        snapshot: ProcessSnapshot,
        now: TimeInterval,
        appIsActive: Bool = NSApp.isActive
    ) {
        column.trackForegroundAgent(foregroundProcess, snapshot: snapshot, now: now)
        column.noteTranscriptGrowth(foreground: foregroundProcess, now: now)
        guard let pty = column.pty else { return }
        let shown = column.shownProcess(inFront: foregroundProcess, snapshot: snapshot)
        let onScreen = appIsActive && workspace === activeWorkspace
            && workspace.keyboardIndex.flatMap { workspace.columns[safe: $0] } === column
        // Taken only when it can be delivered: an alert goes out once.
        if !onScreen, let reason = pty.takeAgentStuckAlert(
            now: now, waitThreshold: stuckAgentWaitThreshold, foreground: shown
        ) {
            column.notifyAgentAttention(reason: reason)
        }
        if !onScreen, column.takeLaunchAlert() { column.notifyAgentAttention(reason: .didNotStart) }
        recordLaunchFailure(of: column, in: workspace, now: now)
        column.refreshFailedLaunch(snapshot: snapshot, now: ProcessInfo.processInfo.systemUptime)
        let stuck = pty.agentStuckState(now: now, waitThreshold: stuckAgentWaitThreshold, foreground: shown)
        if case .exitedMidTurn(let exit)? = stuck {
            column.showAgentExit(exit)
        } else {
            column.showAgentExit(nil)
        }
    }

    func recordLaunchFailure(of column: ColumnState, in workspace: WorkspaceState, now: TimeInterval) {
        if let launch = column.shellLaunch, let notice = launch.notStartedNotice, let agentUUID = column.agentUUID,
           let recorded = MissionStore.shared.noteDidNotStart(
               launchID: launch.id, childWorkspaceID: workspace.id, childAgentUUID: agentUUID, message: notice, at: now
           ) {
            resumeRestingRecipient(of: recorded)
            typeMissionMessagesSoon()
        }
    }

    /// While Nirux is in the background the heartbeat stops, and a blocked
    /// agent fires no hook to refresh anything: a slow watch keeps the
    /// stuck-agent alerts going — the long wait, the confirmed exit — for
    /// the user who is away. Half a minute is well inside the minutes a
    /// wait threshold counts, and one process-table scan per tick is cheap.
    static let stuckWatchInterval: TimeInterval = 30

    func startStuckWatch() {
        guard stuckWatchTimer == nil else { return }
        stuckWatchTimer = Timer.scheduledTimer(withTimeInterval: Self.stuckWatchInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let snapshot = self.readsProcesses()
                self.refreshStuckAgents(snapshot: snapshot)
                self.readCodexAgents(snapshot: snapshot)
                self.resumeCutTurns(snapshot: snapshot)
                self.syncCloudJournalsAway(snapshot: snapshot)
                self.refreshCloudStatuses()
            }
        }
        stuckWatchTimer?.tolerance = 3
    }

    func stopStuckWatch() {
        stuckWatchTimer?.invalidate()
        stuckWatchTimer = nil
    }

    /// The stuck-agent pass alone, for every column: no status tick, no
    /// sidebar rebuild.
    func refreshStuckAgents(
        snapshot: ProcessSnapshot = ProcessSnapshot(),
        now: TimeInterval = Date().timeIntervalSince1970,
        appIsActive: Bool = NSApp.isActive
    ) {
        for workspace in workspaces {
            for column in workspace.columns {
                refreshStuckAgent(
                    column, in: workspace,
                    foregroundProcess: column.pty?.foregroundProcess(snapshot: snapshot), snapshot: snapshot, now: now,
                    appIsActive: appIsActive
                )
            }
        }
        closeEndedAgentSessions(now: now)
        // A child's question nobody answered comes to the user away too.
        noteMissionQuestionHandOffs(missionQuestions(foreground: { $0.pty?.foregroundProcess(snapshot: snapshot) }, now: now))
        // The log, and one more try, away too.
        checkMissionWaits(snapshot: snapshot, now: now)
        // Pull requests, the ones a merge wait follows among them, away too.
        refreshPullRequestsAway()
        refreshAsked(now: now)
        sweepMergeWaits(now: now)
        runTaskQueues(now: now)
        tellAskers(snapshot: snapshot)
    }

    /// What the column's row shows of a stuck agent.
    func sidebarStuckState(
        of column: ColumnState,
        foregroundProcess: ForegroundProcess?,
        snapshot: ProcessSnapshot,
        now: TimeInterval
    ) -> SidebarStuckState? {
        guard let pty = column.pty else { return nil }
        if let stuck = column.shellLaunch?.stuckState { return stuck }
        let shown = column.shownProcess(inFront: foregroundProcess, snapshot: snapshot)
        switch pty.agentStuckState(now: now, waitThreshold: stuckAgentWaitThreshold, foreground: shown) {
        case .waiting(let reason, let since)?:
            return .waiting(reason, duration: (now - since).shortDuration)
        case .stoppedOnError(let failure)?:
            let resume = shown == foregroundProcess
                ? SidebarStuckState.Resume(pty.agentResumeRefusal(foreground: foregroundProcess, snapshot: snapshot, now: now))
                : .underLauncher
            return .stoppedOnError(kind: failure.kind, detail: failure.detail, failedAt: failure.failedAt, resume: resume)
        case .exitedMidTurn(let exit)?:
            return .exitedMidTurn(agent: exit.agent)
        case .silent(let silence)?:
            return .silent(
                duration: (now - silence.startedAt).shortDuration, since: silence.since,
                interruptible: pty.silentInterruptPlan(foreground: foregroundProcess).offersEsc
            )
        case nil:
            return nil
        }
    }

    /// Resume clicked under a column whose turn failed: `continue` goes to
    /// its `claude` only if that is still the failure the button showed
    /// and the agent is back at its prompt (see `resumeRefusal`). Without a
    /// click, only a turn Nirux knows the cut of goes on (`resumeCutTurns`).
    func resumeFailedAgent(workspaceIndex: Int, columnIndex: Int, failedAt: TimeInterval) {
        // A prompt or a dialog may still wait out the hook queue's drain
        // debounce: apply it before deciding.
        guard AgentHookCenter.shared.drain() else { return showToast(Self.hooksStillComing) }
        let snapshot = ProcessSnapshot()
        defer { updateSidebar(snapshot: snapshot) }
        guard let (_, pty) = stuckAgentTerminal(workspaceIndex: workspaceIndex, columnIndex: columnIndex) else { return }
        let refusal = pty.agentTurnFailure?.failedAt == failedAt
            ? pty.startResume(snapshot: snapshot, now: Date().timeIntervalSince1970)
            : .notStopped
        if let refusal { return showToast(Self.resumeRefusalText(refusal)) }
        typeContinue(into: pty, snapshot: snapshot, byItself: false, for: workspaces[workspaceIndex].title)
    }

    /// Start again clicked under an agent that didn't start: its launch runs
    /// once more as its shell's command, if that is still what the row showed
    /// and nothing the shell started would end with it.
    func startLaunchAgain(workspaceIndex: Int, columnIndex: Int) {
        let snapshot = ProcessSnapshot()
        defer { updateSidebar(snapshot: snapshot) }
        guard let (column, pty) = stuckAgentTerminal(workspaceIndex: workspaceIndex, columnIndex: columnIndex),
              let launch = column.shellLaunch, launch.didNotStart else { return }
        guard pty.hasExited || Self.shellIsAlone(pty, snapshot: snapshot) else { return showToast(Self.somethingElseRuns) }
        if let id = launch.sessionID {
            if let held = otherHolder(of: id, agent: launch.agent, outside: column, snapshot: snapshot),
               let workspace = workspaces.first(where: { $0.id == held.workspaceID }),
               let index = workspace.columns.firstIndex(where: { $0.id == held.columnID }) {
                focusWorkspace(id: workspace.id, column: index)
                return showToast("This conversation is open in another column")
            }
            guard !sessionResume.inFlight.contains(AgentSessionRecord.key(agent: launch.agent.rawValue, sessionID: id))
            else { return showToast("This conversation is already resuming") }
            sessionResume.noteLaunch(of: id, in: column, now: ProcessInfo.processInfo.systemUptime)
        }
        sideEffects.launchAgent(column, launch.command, launch.agent, launch.setupAgain, sessionID: launch.sessionID, waitingFor: .onTerminal)
    }

    /// Show clicked under a launch still in its shell's startup files: its
    /// terminal comes to the front, where the startup waits.
    func showLaunchTerminal(workspaceIndex: Int, columnIndex: Int) {
        guard let workspace = workspaces[safe: workspaceIndex], workspace.columns.indices.contains(columnIndex) else { return }
        openWorkspace(id: workspace.id)
        focusColumnByIndex(columnIndex)
    }

    static let somethingElseRuns = "Something else runs in that terminal now"

    /// The terminal's shell at its own prompt, with no program or job on
    /// its terminal: starting it again ends nothing the user started. A
    /// prompt's helper on a terminal of its own (zsh-async's zpty worker)
    /// doesn't count; an empty process-table read never says alone.
    static func shellIsAlone(_ pty: PtySession, snapshot: ProcessSnapshot) -> Bool {
        guard let shellPID = pty.shellPID else { return false }
        return snapshot.treeOnTerminal(of: shellPID)?.count == 1
    }

    static let hooksStillComing = "Its agent's hooks are still coming in: click again in a moment."

    /// Interrupt clicked under a turn gone silent: Esc goes to its `claude`
    /// only while that silence lasts (see `interruptSilentTurn`). Never
    /// Enter: the user sends their message again. Once the turn is over,
    /// the Mission messages waiting for it go in.
    func interruptSilentAgent(workspaceIndex: Int, columnIndex: Int, since: TimeInterval) {
        // A hook may still wait out the queue's drain debounce: the agent
        // may have moved on.
        guard AgentHookCenter.shared.drain() else { return showToast(Self.hooksStillComing) }
        let snapshot = ProcessSnapshot()
        defer { updateSidebar(snapshot: snapshot) }
        guard let (column, pty) = stuckAgentTerminal(workspaceIndex: workspaceIndex, columnIndex: columnIndex) else { return }
        let transcript = pty.agentTranscriptPath
        let (sentAt, offset) = (Date(), transcript.map(TranscriptLastMessage.size(of:)) ?? 0)
        let outcome = pty.interruptSilentTurn(
            since: since, waitThreshold: stuckAgentWaitThreshold, snapshot: snapshot, now: sentAt.timeIntervalSince1970
        )
        showToast(Self.interruptText(outcome))
        switch outcome {
        case .promptGivenBack:
            turnInterrupted(in: column, at: sentAt)
        case .stopping(let promptAt):
            guard let transcript else { return }
            let esc = SentInterrupt(column: column, pty: pty, transcript: transcript, offset: offset, sentAt: sentAt, promptAt: promptAt)
            followInterrupt(esc) { [weak self] progress, _ in
                if progress == .notShownYet { self?.showToast("Esc went in, but Claude shows no interrupt yet: see its terminal") }
            }
        case .notSilent, .noProcesses, .refused:
            break
        }
    }

    /// Reads of the transcript, half a second apart, before saying an Esc
    /// Nirux sent didn't take.
    static let interruptReadsBeforeAnswer = 8

    /// An Esc Nirux pressed in a turn (the Interrupt button, the Lead's
    /// interrupt_task), until Claude's transcript shows it.
    struct SentInterrupt {
        weak var column: ColumnState?
        /// The terminal the Esc went into: the column may restart its own.
        weak var pty: PtySession?
        let transcript: String
        /// Its size when the Esc went.
        let offset: UInt64
        let sentAt: Date
        /// The prompt whose turn it stops.
        let promptAt: TimeInterval
    }

    /// Where a `SentInterrupt` stands, as `followInterrupt` reports it.
    enum InterruptProgress: Equatable {
        /// No interrupt shown `interruptReadsBeforeAnswer` reads in: the reads go on.
        case notShownYet
        /// None in `interruptReads`: Claude may hang on, and its silence shows again.
        case ignored
        case columnClosed
        case terminalRestarted
        /// Claude stopped the turn, but works on a newer prompt since, or on
        /// a message queued in that turn.
        case superseded
        /// The Esc came before Claude's first word: the prompt is back in its box.
        case promptGivenBack
        /// Claude stopped the turn: the messages waiting for it go in next.
        case interrupted
    }

    /// Reads Claude's transcript for the interrupt `esc` caused (Claude
    /// fires no Stop for it), every half second off the main thread, and
    /// moves the turn on from what it shows. `onProgress` hears, on the main
    /// thread, `.notShownYet` at most once, then the outcome that ends the
    /// reads, each with its read.
    func followInterrupt(
        _ esc: SentInterrupt, read: Int = 1,
        onProgress: @escaping @MainActor @Sendable (_ progress: InterruptProgress, _ read: Int) -> Void
    ) {
        let (transcript, sentAt, offset) = (esc.transcript, esc.sentAt, esc.offset)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            Self.offMain({ TranscriptLastMessage.interrupt(path: transcript, since: sentAt, after: offset) }) { shown in
                guard let self else { return }
                guard let column = esc.column else { return onProgress(.columnClosed, read) }
                guard let pty = esc.pty, column.pty === pty else { return onProgress(.terminalRestarted, read) }
                guard let shown else {
                    if read > 1, pty.gavePromptBack(since: sentAt.timeIntervalSince1970) {
                        _ = pty.noteInterrupted(promptAt: esc.promptAt)
                        pty.notePromptGivenBack()
                        onProgress(.promptGivenBack, read)
                        self.turnInterrupted(in: column, at: esc.sentAt)
                        return self.updateSidebar()
                    }
                    guard read >= self.interruptReads else {
                        if read == Self.interruptReadsBeforeAnswer { onProgress(.notShownYet, read) }
                        return self.followInterrupt(esc, read: read + 1, onProgress: onProgress)
                    }
                    pty.noteInterruptIgnored(promptAt: esc.promptAt)
                    self.updateSidebar()
                    return onProgress(.ignored, read)
                }
                // What its hooks said meanwhile: a dialog the Esc closed.
                AgentHookCenter.shared.drain()
                guard shown == .stopped, pty.noteInterrupted(promptAt: esc.promptAt) else { return onProgress(.superseded, read) }
                onProgress(.interrupted, read)
                self.turnInterrupted(in: column, at: esc.sentAt)
                self.updateSidebar()
            }
        }
    }

    /// Nirux's Esc of `sentAt` ended the turn in `column`, with no Stop: a
    /// wake's turn is over with it, and the Mission messages waiting go in.
    func turnInterrupted(in column: ColumnState, at sentAt: Date) {
        wakeTurnStopped(in: column, at: sentAt.timeIntervalSince1970)
        typeMissionMessages()
    }

    /// The column a stuck agent's button aims at, and its terminal; nil,
    /// with a toast, once either is gone.
    private func stuckAgentTerminal(workspaceIndex: Int, columnIndex: Int) -> (ColumnState, PtySession)? {
        guard workspaces.indices.contains(workspaceIndex),
              let column = workspaces[workspaceIndex].columns[safe: columnIndex]
        else {
            showToast("That agent’s column was closed")
            return nil
        }
        guard let pty = column.pty else {
            showToast("That column has no terminal")
            return nil
        }
        return (column, pty)
    }

    /// What Interrupt did, or why it pressed nothing.
    static func interruptText(_ outcome: SilentInterrupt) -> String {
        switch outcome {
        case .promptGivenBack: "Esc sent: your prompt is back in Claude’s box. Press Enter there to send it again"
        case .stopping: "Esc sent: Claude stops the turn. Tell it how to go on"
        case .notSilent: "Claude moved on: it isn’t silent any more"
        case .noProcesses: "Nirux couldn’t read the running processes: try again in a moment"
        case .refused(.alreadySent): "Esc already went into this turn"
        case .refused(.dialog): "A dialog waits in its terminal: answer it there"
        case .refused(.typed): "Keys were typed at its prompt since: press Esc in its terminal yourself"
        case .refused: "Press Esc in its terminal: Nirux can’t tell this turn is safe to interrupt"
        }
    }

    /// Why Resume sent nothing.
    static func resumeRefusalText(_ refusal: AgentResumeRefusal) -> String {
        switch refusal {
        case .notStopped: "The agent is no longer stopped on that error"
        case .notClaude: "That Claude session is no longer running"
        case .notAtPrompt: "Claude isn’t back at its prompt yet"
        case .userTyped: "There’s a draft at Claude’s prompt: send “continue” yourself"
        case .needsFix: "This error needs your fix first: see the terminal"
        case .alreadySent: "“continue” was just sent"
        }
    }

    /// Resume Session on an agent that died mid-turn: its conversation
    /// reopens with the flags it ran with, as the command of its shell
    /// started again — only from the shell's own prompt, with no program or
    /// job of its own, and the user has not typed there since (typing
    /// dismisses the notice).
    func resumeExitedAgent(in workspace: WorkspaceState, column: ColumnState) {
        let snapshot = ProcessSnapshot()
        defer { updateSidebar(snapshot: snapshot) }
        guard let pty = column.pty, !pty.hasExited else { return showToast("That terminal has closed") }
        guard let exit = pty.agentMidTurnExit, exit.agent == .claude else {
            return showToast("There’s no Claude session to resume there")
        }
        guard Self.shellIsAlone(pty, snapshot: snapshot) else { return showToast(Self.somethingElseRuns) }
        let command = resumeLaunchCommand(
            .claude(resume: exit.sessionID.map { .session($0) } ?? .picker, mode: ClaudeLaunchMode.detect(arguments: exit.arguments) ?? .default,
                   model: AgentModels.launchModel(arguments: exit.arguments)),
            in: workspace, column: column
        )
        column.dismissAgentExit()
        sideEffects.launchAgent(column, command, .claude, nil, sessionID: exit.sessionID)
    }
}
