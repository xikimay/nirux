import AppKit
import NiruxCore

/// A kept agent's wake (`AgentWake`): wake_me notes it, the minute's
/// check delivers it to its agent once due, its row offers Wake
/// Now and Cancel Wake. Its watch's look and another agent's message go
/// the same way, the first of the three (`WorkspaceState.nextWake`).
extension NiruxShellView {
    // MARK: wake_me

    func noteWake(_ arguments: [String: Any], from caller: WorkspaceState, column: ColumnState?, foreground: ForegroundProcess?, callerThreadID: String?, answer: LeadAnswer) {
        guard caller.isResident else {
            return answer("Only a task the user keeps as an agent has wakes: they keep it with Promote to Agent… on its row. "
                + "Nothing was noted.", true)
        }
        guard !caller.startedOutsideNirux else {
            return answer("This workspace was opened by a link from outside Nirux: its agents can't note wakes.", true)
        }
        guard let column, let agentUUID = column.agentUUID, let foreground, let cli = foreground.interactiveAgent?.wakeCLI else {
            return answer("Nirux can wake Claude Code, Codex and Antigravity agents only. Nothing was noted.", true)
        }
        let now = Date().timeIntervalSince1970
        let zone = TimeZone.current
        let reason = arguments["reason"] as? String ?? ""
        switch AgentWake.noted(at: arguments["at"] as? String ?? "", reason: reason, now: now, timeZone: zone, agentUUID: agentUUID, cli: cli) {
        case .failure(let refusal):
            answer(refusal.message(now: now, timeZone: zone), true)
        case .success(var wake):
            wake.callerThread = callerThreadID.map(AgentWake.CallerThread.session)
            let replaced = caller.wake
            // A launch may have succeeded after its confirmation timed out.
            if let replaced, replaced.cli == cli, replaced.opens(foreground.arguments, timeZone: zone) {
                caller.wokeAt = replaced.counted(in: caller.wokeAt, openedWith: foreground.arguments, at: now, timeZone: zone)
                noteOpened(on: caller, in: column, foreground)
            }
            caller.wake = wake
            saveState()
            updateSidebar()
            var said = "Noted: Nirux wakes you on \(AgentWake.stamp(wake.at, timeZone: zone)) (\(zone.identifier)) for: \(wake.reason)."
            if let replaced { said += " It replaces your wake of \(AgentWake.stamp(replaced.at, timeZone: zone)): one at a time." }
            switch wakeHold(of: caller, now: wake.at) {
            case .mergeTrain?:
                said += " A merge train is holding this wake now. If the hold is still in effect then, the wake waits."
            case .overBudget?:
                said += " This task is past its space's week budget: the wake waits until the user lets it go on, or the week's spend falls."
            case .dailyCap?:
                said += " You woke by yourself \(AgentWake.dailyCap) times today, the most in a day: "
                    + "the wake waits until the user lets it go, or for midnight."
            case nil:
                break
            }
            answer(said, false)
        }
    }

    // MARK: Writing it

    /// Each kept agent's wake that is due, written: once a minute, after a
    /// turn ends. Nothing is read while none is due, and none goes by
    /// itself before the first usage report tells the week budget; nor does
    /// a turn the quit cut (`goOn`).
    func checkAgentWakes(now: TimeInterval = Date().timeIntervalSince1970, snapshot: () -> ProcessSnapshot = { ProcessSnapshot() }) {
        settleTalks(now: now)
        let budgetKnown = usageMonitor?.report != nil
        if budgetKnown { for task in workspaces { goOn(task, now: now) } }
        let due = workspaces.filter { task in
            task.isResident && task.dueWakes(now: now).contains { $0.byUser || budgetKnown }
        }
        guard !due.isEmpty else { return }
        let snapshot = snapshot()
        for task in due { wake(task, now: now, snapshot: snapshot, userWakesOnly: !budgetKnown) }
    }

    /// What `task`'s wake does now, done; nil when it isn't due, or its
    /// agent cannot be reached now.
    @discardableResult
    func wake(_ task: WorkspaceState, now: TimeInterval, snapshot: ProcessSnapshot, userWakesOnly: Bool = false) -> AgentWake.Step? {
        guard !task.isTypingMessage else { return nil }
        let due = task.dueWakes(now: now).filter { !userWakesOnly || $0.byUser }
        // Why: after /resume, only a turn's Stop hook names agy's conversation. agy waits for that hook (30 s at most)
        // before it says the turn is over (1.6.4); a turn with none is `endedUnnamedTurn`.
        if due.contains(where: { $0.cli == .agy }), !hooksReadBeforeTyping() { return nil }
        var waiting: AgentWake.Step?
        for wake in due {
            guard let target = wakeTarget(task, wake: wake, snapshot: snapshot, now: now) else { continue }
            let step = deliver(wake, to: target, of: task, now: now, snapshot: snapshot)
            switch step {
            case .write, .spent, .resume: return step
            default: if waiting == nil { waiting = step }
            }
        }
        return waiting
    }

    private func deliver(_ wake: AgentWake, to target: WakeTarget, of task: WorkspaceState, now: TimeInterval, snapshot: ProcessSnapshot) -> AgentWake.Step {
        let step = wake.step(target.agent, now: now)
        // A message keeps its own words: the merge is said at a wake or a look.
        let merged = wake.talk == nil ? mergedNote(of: task) : nil
        let prompt = {
            wake.prompt(now: now, timeZone: .current, other: wake.talk.map(self.otherAgent) ?? "") + (merged.map { " " + $0.words } ?? "")
        }
        switch step {
        case .write(fresh: true, _):
            startAgent(task, in: target.column, for: wake, saying: prompt(), model: target.model, now: now, telling: merged?.number)
        case .write(fresh: false, _):
            guard let foreground = target.foreground else { break }
            switch wake.cli {
            case .claude, .agy:
                type(wake, saying: prompt(), into: target.column, of: task, keepingInFront: foreground.instance, now: now, telling: merged?.number)
            case .codex:
                guard queue(wake, saying: prompt(), into: target.column, of: task, snapshot: snapshot, now: now, telling: merged?.number) else { return .wait }
            }
        case .resume:
            let live = Self.liveSessionIDs(in: workspaces)
            if wake.cli != .claude {
                // With its hooks off, agy goes on in its folder's last conversation, as Resume does.
                guard let launch = target.column.deferredAgent?.launch, launch.sessionID != nil || wake.cli == .agy && wake.callerThread == nil,
                      launch.openingElsewhere(live) == launch,
                      !needsCodexModeConfirmation(target.column, in: task) else { return .wait }
            }
            guard resumeDeferredAgent(target.column, in: task, liveSessions: live) else { return .wait }
            updateSidebar()
        case .spent:
            task[keyPath: wake.slot] = wake.again(after: now, timeZone: .current)
            task.wokeAt = wake.counted(in: task.wokeAt, openedWith: target.foreground?.arguments ?? [], at: now, timeZone: .current)
            if let foreground = target.foreground { noteOpened(on: task, in: target.column, foreground) }
            noteWent(wake, into: target.column, at: now)
            noteTalkTurn(wake, of: task, in: target.column, at: now, inputAt: target.column.pty?.lastUserInputAt)
            saveState()
            updateSidebar()
        case .sleep, .retryLater, .hold, .wait, .waitForAgent:
            break
        }
        return step
    }

    /// Its cut turns go on as a wake goes: each conversation resumed and
    /// told once (`RelaunchResume.continueText`), counted once in its day;
    /// held as a wake is, until the user's press (`byUser`). One that can't
    /// resume (another terminal runs its conversation) rests as a task's
    /// does. False when none went.
    @discardableResult
    func goOn(_ task: WorkspaceState, byUser: Bool = false, now: TimeInterval) -> Bool {
        let cut = cutColumns(of: task)
        guard !cut.isEmpty, byUser || wakeHold(of: task, now: now) == nil, !resumingTasks.contains(task.id), !cloudHolds(task)
        else { return false }
        let liveSessions = Self.liveSessionIDs(in: workspaces)
        var went = false
        for column in cut {
            guard let launch = column.deferredAgent?.launch, let notice = Self.continueNotice(for: column, in: task, now: now) else { continue }
            guard launch.openingElsewhere(liveSessions) == launch else {
                column.letDeferredAgentRest()
                continue
            }
            // One that couldn't resume now tries again at the next check.
            guard resumeDeferredAgent(column, in: task, liveSessions: liveSessions) else { continue }
            pendingLeadNotices.append(notice)
            went = true
        }
        if went {
            task.wokeAt = AgentWake(at: now, reason: RelaunchResume.continueText, byUser: byUser)
                .counted(in: task.wokeAt, at: now, timeZone: .current)
            typeLeadNotices()
            saveState()
        }
        updateSidebar()
        return went
    }

    /// The hold on a turn the quit cut, while one holds it.
    func heldGoOn(of task: WorkspaceState, now: TimeInterval) -> AgentWake.Hold? {
        cutColumns(of: task).isEmpty ? nil : wakeHold(of: task, now: now)
    }

    /// A train can still be checking a merge when GitHub already calls the pull request merged.
    func wakeHold(of task: WorkspaceState, now: TimeInterval) -> AgentWake.Hold? {
        if !task.pullRequestReadFailed, let pr = task.prInfo, let repository = GitHubRepository(pullRequestURL: pr.url) {
            if mergeQueueHolds(pr) { return .mergeTrain }
            if !mergeQueues.values.contains(where: { $0.queueRepository == repository && $0.isRunning && !$0.isDryRun }),
               MergeQueueLock.mayBeHeld(at: mergeQueueLockFolder.appendingPathComponent(MergeQueueLock.fileName(for: repository))) {
                return .mergeTrain
            }
        } else if !task.isOutsideGitRepository && (task.pullRequestReadFailed || task.pullRequestReadAt == nil || task.prInfo != nil) {
            if mergeQueues.values.contains(where: { $0.isRunning || $0.runsElsewhere })
                || MergeQueueLock.anyMayBeHeld(in: mergeQueueLockFolder) { return .mergeTrain }
        }
        return AgentWake.hold(overBudget: isOverBudget(task), wokeAt: task.wokeAt, now: now, timeZone: .current)
    }

    /// Its pull request merged since it was last told: said once, after its
    /// next wake's words, so its next change starts off the merged branch.
    func mergedNote(of task: WorkspaceState) -> (number: Int, words: String)? {
        guard let pullRequest = task.prInfo, pullRequest.state == .merged, task.mergeTold != pullRequest.number else { return nil }
        return (pullRequest.number, "Your pull request #\(pullRequest.number) merged: start your next change on a new branch "
            + "from the freshly fetched base, not on this one.")
    }

    private struct WakeTarget {
        let column: ColumnState
        /// The interactive process in this terminal.
        let foreground: ForegroundProcess?
        /// The model to keep on a fresh start.
        let model: String?
        let agent: AgentWake.Agent
    }

    /// The column a wake goes to, and its row reads: the one that noted it
    /// while its CLI runs or waits to resume there, else the task's
    /// worker.
    func wakeColumn(_ task: WorkspaceState, wake: AgentWake, snapshot: ProcessSnapshot) -> ColumnState? {
        let terminals = task.columns.filter { $0.pty != nil && !$0.isClosing }
        let noted = wake.agentUUID.flatMap { uuid in terminals.first { $0.agentUUID == uuid } }
        if let thread = wake.callerThread {
            if let noted, noted.deferredAgent == nil, thread.matches(noted.wakeThread(snapshot: snapshot)) { return noted }
            if let live = terminals.first(where: { $0.deferredAgent == nil && thread.matches($0.wakeThread(snapshot: snapshot)) }) { return live }
            if let paused = terminals.first(where: { thread.matches($0.wakeThread(snapshot: snapshot)) }) { return paused }
        }
        if let noted, noted.runningOrDeferredAgent(snapshot: snapshot)?.wakeCLI == wake.cli { return noted }
        return taskWorker(task, snapshot: snapshot) ?? noted
    }

    /// What waits for Codex's thread `old` waits for `new`, where it goes on.
    func followCodexThread(_ old: String, to new: String) {
        let old = AgentWake.CallerThread.session(old)
        for task in workspaces {
            for slot in [\WorkspaceState.wake, \.watch, \.message] {
                guard case .session(let id) = task[keyPath: slot]?.callerThread, old.matches(id) else { continue }
                task[keyPath: slot]?.callerThread = .session(new)
            }
            if old.matches(task.asking?.askingThreadID) { task.asking?.askingThreadID = new }
            if old.matches(task.asking?.deliveredThreadID) { task.asking?.deliveredThreadID = new }
        }
    }

    /// Where `wake` of `task` stands at `now`, as a row says it.
    func wakeState(_ wake: AgentWake, of task: WorkspaceState, now: TimeInterval, snapshot: ProcessSnapshot) -> AgentWake.State {
        let column = wakeColumn(task, wake: wake, snapshot: snapshot)
        // Its column at the user's shell, or a program of theirs: no agent in front, none paused.
        let atShell = column.map { column in
            let foreground = column.pty?.foregroundProcess(snapshot: snapshot)
            return column.pty?.hasExited == false && foreground != nil && column.taskAgentSelection(foreground: foreground) == nil
                && column.deferredAgent == nil
        } ?? false
        var blocked = column?.runningOrDeferredAgent(snapshot: snapshot).flatMap { $0.wakeCLI == wake.cli ? nil : "\($0.productName) runs there" }
        if blocked == nil { blocked = threadRefusal(wake, of: task, in: column, snapshot: snapshot) }
        if wake.cli == .codex, blocked == nil, column?.runsUnprovableCodex(snapshot: snapshot) == true {
            blocked = "start Codex with a prompt or resume its thread"
        }
        return wake.state(now: now, hold: wakeHold(of: task, now: now), atShell: atShell, blocked: blocked)
    }

    private func threadRefusal(_ wake: AgentWake, of task: WorkspaceState, in column: ColumnState?, snapshot: ProcessSnapshot) -> String? {
        guard let column else { return nil }
        switch wake.callerThread {
        case .session? where wake.cli == .agy:
            // One that opened on the wake, its conversation's file gone, has it.
            if let front = column.pty?.foregroundProcess(snapshot: snapshot), wake.opens(front.arguments, timeZone: .current) { return nil }
            if column.runningOrDeferredAgent(snapshot: snapshot) == .agy,
               wake.callerThread?.matches(column.wakeThread(snapshot: snapshot)) != true {
                if let front = column.pty?.foregroundProcess(snapshot: snapshot), column.endedUnnamedTurn(front.instance) {
                    return "send Antigravity a message, so Nirux sees which conversation it shows"
                }
                return "resume the Antigravity conversation that requested this wake"
            }
        case nil:
            if wake.cli == .codex, let id = column.wakeThread(snapshot: snapshot), sessionLedger.codexSession(id, in: task.id) == nil {
                return "waiting for a recorded Codex thread in this task"
            }
        case .unknown: return "Codex did not identify the calling thread"
        case .session(let id):
            guard sessionLedger.codexSession(id, in: task.id) != nil else { return "Codex thread is not recorded for this task" }
            if column.runningOrDeferredAgent(snapshot: snapshot) == .codex,
               wake.callerThread?.matches(column.wakeThread(snapshot: snapshot)) != true {
                return "resume the Codex thread that requested this wake"
            }
        }
        return nil
    }

    /// Its column as a wake reads it: nil while its task switches CLI or
    /// runs on Nirux Cloud, its terminal starts, or another agent runs
    /// there. Cold as the Lead's rule reads it (`ColdLead`).
    private func wakeTarget(_ task: WorkspaceState, wake: AgentWake, snapshot: ProcessSnapshot, now: TimeInterval) -> WakeTarget? {
        guard !snapshot.isEmpty, !task.isClosing, !task.isInactive, !resumingTasks.contains(task.id), !cloudHolds(task),
              let column = wakeColumn(task, wake: wake, snapshot: snapshot), !column.isRestartingShell, threadRefusal(wake, of: task, in: column, snapshot: snapshot) == nil, let pty = column.pty
        else { return nil }
        let hold = wakeHold(of: task, now: now)
        let isWorker = taskWorker(task, snapshot: snapshot) === column
        let latest = usageMonitor?.report?.latestSessions[task.id]
        let spaceAllows = { SpaceDefaultsStore.defaults(forSpace: task.profileID).leadStartsFreshWhenCold }
        if let paused = column.deferredAgent?.launch {
            guard paused.agent.wakeCLI == wake.cli else { return nil }
            // What it had asked the user stays on its row: the wake waits for its answer, as behind a live question.
            if column.deferredAgent?.asked != nil {
                let asking = AgentWake.Agent(terminal: .running(promptFree: false, openedOnTheWake: false), hold: hold, startsFresh: false)
                return WakeTarget(column: column, foreground: nil, model: paused.model, agent: asking)
            }
            let cold = wake.cli == .claude && isWorker && ColdLead.startsFresh(
                latest: latest, sessionID: paused.sessionID, runningSince: 0, now: now, spaceAllows: spaceAllows(), holdings: LeadHoldings()
            )
            return WakeTarget(column: column, foreground: nil, model: paused.model, agent: .init(terminal: .paused, hold: hold, startsFresh: cold))
        }
        if pty.hasExited {
            return WakeTarget(column: column, foreground: nil, model: nil, agent: .init(terminal: .exited, hold: hold, startsFresh: true))
        }
        guard let foreground = pty.foregroundProcess(snapshot: snapshot) else { return nil }
        switch column.runningOrDeferredAgent(snapshot: snapshot) {
        case nil:
            return WakeTarget(column: column, foreground: nil, model: nil, agent: .init(terminal: .shell, hold: hold, startsFresh: true))
        case let agent? where agent.wakeCLI == wake.cli && foreground.interactiveAgent == agent:
            break
        default:
            return nil
        }
        // A question to the user stays on top: the wake waits for its answer.
        // Where an Esc stopped Codex, its queue starts nothing.
        let refusal = wake.cli == .codex ? column.codexMissionRefusal(runningSince: now, snapshot: snapshot)
            : pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: snapshot, agent: CodingAgent(wake.cli))
        let free = refusal == nil && !pty.restsAfterEsc(foreground)
            && pty.agentQuestion(foreground: foreground) == nil
        // Read only at a free prompt, which holds nothing: no turn, dialog, question or draft.
        let cold = wake.cli == .claude && free && isWorker && ColdLead.startsFresh(
            latest: latest, sessionID: column.claudeSessionID(of: foreground), runningSince: foreground.instance.startedAt, now: now,
            spaceAllows: spaceAllows(), holdings: LeadHoldings()
        )
        let terminal = AgentWake.Agent.Terminal.running(promptFree: free, openedOnTheWake: wake.opens(foreground.arguments, timeZone: .current))
        return WakeTarget(
            column: column, foreground: foreground, model: AgentModels.launchModel(arguments: foreground.arguments),
            agent: .init(terminal: terminal, hold: hold, startsFresh: cold)
        )
    }

    /// `task`'s wake went when the agent opened on it in `column`. The
    /// turn it opened on still runs, no key in its terminal: its end tells
    /// what it found. Else its row says that it woke.
    private func noteOpened(on task: WorkspaceState, in column: ColumnState, _ foreground: ForegroundProcess) {
        let startedAt = foreground.instance.startedAt
        guard let pty = column.pty else { return }
        if max(pty.lastInputAt, pty.agentLastTurnEndedAt) < startedAt {
            column.wakeWent(at: startedAt, codexPrompt: foreground.interactiveAgent == .codex ? CodexLaunch.prompt(of: foreground) : nil)
            endAgyWakes(in: task)
        } else {
            _ = task.wakeTurnEnded(wokeAt: startedAt, nil)
        }
    }

    func endCodexWake(_ event: AgentHookEvent, in column: ColumnState, of task: WorkspaceState, snapshot: ProcessSnapshot) -> Bool {
        guard task.isResident, let pty = column.pty, let foreground = pty.foregroundProcess(snapshot: snapshot),
              foreground.interactiveAgent == .codex, let thread = column.provenCodexSessionID(of: foreground),
              thread == event.sessionID, let emitter = event.emitterProcess, pty.isProcessInForegroundJob(emitter, snapshot: snapshot)
        else { return false }
        var changed = false
        if let turn = column.wakeTurn {
            guard let digest = turn.codexPromptDigest, digest == event.notePromptDigest,
                  let wake = column.takeWakeTurn(endedAt: event.timestamp, by: foreground.instance) else { return false }
            changed = task.wakeTurnEnded(wokeAt: wake.wokeAt, nil)
        }
        let previous = task.talkTurn
        agentTurnEnded(in: task, column: column, at: event.timestamp)
        return changed || task.talkTurn != previous
    }

    /// The turn an `agy` of `task` ended ends the wake and the question that
    /// went before it. It may say so twice.
    func endAgyWakes(in task: WorkspaceState) {
        guard task.isResident, task.talkTurn != nil || asker(answeredBy: task) != nil || task.columns.contains(where: { $0.wakeTurn != nil })
        else { return }
        let snapshot = readsProcesses()
        for column in task.columns {
            guard let agy = column.pty?.foregroundProcess(snapshot: snapshot), agy.interactiveAgent == .agy,
                  let turn = column.pty?.agyTurn, turn.process == agy.instance, let end = turn.ended else { continue }
            if let wake = column.takeWakeTurn(endedAt: turn.saidAt, by: agy.instance), task.wakeTurnEnded(wokeAt: wake.wokeAt, nil) {
                saveState()
                updateSidebar()
            }
            agentTurnEnded(in: task, column: column, at: turn.saidAt, failed: end == .error)
        }
    }

    private func noteContext(for wake: AgentWake) -> AgentNoteSource.Context? {
        .init(wake: wake, peer: wake.talk.map(otherAgent))
    }

    /// Nirux's Esc at `time` stopped the turn in `column`, and no Stop says
    /// so: the wake that went before it is over, and its row says that it woke.
    func wakeTurnStopped(in column: ColumnState, at time: TimeInterval) {
        guard let task = workspaces.first(where: { $0.columns.contains { $0 === column } }) else { return }
        agentTurnEnded(in: task, column: column, at: time)
        guard let wake = column.takeWakeTurn(endedAt: time, by: nil), task.wakeTurnEnded(wokeAt: wake.wokeAt, nil) else { return }
        saveState()
        updateSidebar()
    }

    /// Typed as a Mission's message is; the wake is spent once it starts,
    /// what follows it noted in its place (`AgentWake.again`): back when
    /// none of it went in, else counted in its day: its Enter went, the
    /// turn it starts is the wake's; held back, its row says that it woke.
    func type(
        _ wake: AgentWake, saying prompt: String, into column: ColumnState, of task: WorkspaceState, keepingInFront process: ProcessInstance,
        now: TimeInterval, telling merged: Int? = nil
    ) {
        guard let pty = column.pty, let paste = TypedPromptSanitizer.bracketedPaste(for: prompt) else { return }
        let next = wake.again(after: now, timeZone: .current)
        if wake.talk != nil {
            task.isTypingMessage = true
        } else {
            task[keyPath: wake.slot] = next
        }
        saveState()
        updateSidebar()
        let context = noteContext(for: wake)
        let thread = wake.cli == .agy ? column.wakeThread(snapshot: ProcessSnapshot()) : nil
        typeMissionPrompt(paste, into: pty, keepingInFront: process) { [weak self, weak task, weak column] typed in
            guard let self, let task else { return }
            // Another agent's message its agent can't have read whole goes again.
            let again = typed == .left || (wake.talk != nil && [.cut, .endedBeforeEnter].contains(typed))
            if wake.talk != nil {
                task.isTypingMessage = false
                if !again, task.message?.talk == wake.talk { task.message = nil }
            }
            if !again {
                task.wokeAt = wake.counted(in: task.wokeAt, at: now, timeZone: .current)
                if let merged { task.mergeTold = merged }
                self.noteWent(wake, into: column, at: now, thread: thread)
                // Left for the user's Enter, the turn it starts is the user's.
                if typed == .sent { self.noteTalkTurn(wake, of: task, in: column, at: now, inputAt: column?.pty?.lastUserInputAt) }
                if typed == .sent {
                    column?.noteTurn = context.map {
                        .init(prompt, context: $0, at: now, delivery: .typed(process, inputAt: pty.lastInputAt))
                    }
                    column?.wakeWent(at: now)
                    if wake.cli == .agy {
                        self.checkStarted(process, in: pty, since: now) { [weak column, weak task] shell in
                            guard let task, task.isResident, !task.isClosing, column?.wakeTurn?.wokeAt == now else { return }
                            shell.showToast("Antigravity in “\(task.title)” hasn’t started the wake typed into its prompt.")
                        }
                    }
                } else if task.wakeTurnEnded(wokeAt: now, nil) { self.updateSidebar() }
                self.saveState()
            }
            if again, wake.talk == nil, task.isResident, task[keyPath: wake.slot] == next {
                task[keyPath: wake.slot] = wake
                self.saveState()
                self.updateSidebar()
            }
            guard let talk = wake.talk else { return self.reportUnsent(typed, what: "its wake", for: task.title, telling: nil) }
            let what = if case .question = talk { "The question of “\(self.otherAgent(of: talk))”" } else { "What came of its question" }
            switch typed {
            case .cut: self.showToast("\(what) was cut off in the prompt of “\(task.title)”: clear it there, and Nirux types it again.")
            case .endedBeforeEnter: self.showToast("\(what) went into the prompt of “\(task.title)”, but its \(wake.cli.name) ended before Enter: it goes again once \(wake.cli.name) runs there, or on Wake Now.")
            default: self.reportUnsent(typed, what: what.prefix(1).lowercased() + what.dropFirst(), for: task.title, telling: nil)
            }
        }
        missionWaits.noteTyped(into: column, at: now)
    }

    private func queue(
        _ wake: AgentWake, saying prompt: String, into column: ColumnState, of task: WorkspaceState, snapshot: ProcessSnapshot,
        now: TimeInterval, telling merged: Int?
    ) -> Bool {
        let next = wake.again(after: now, timeZone: .current)
        guard let recipient = sessionLedger.codexSession(column.wakeThread(snapshot: snapshot), in: task.id),
              wake.callerThread?.matches(recipient.sessionID) != false else { return false }
        return enqueueForCodex(prompt, in: column, runningSince: now, snapshot: snapshot, now: now, callerThread: .session(recipient.sessionID), stalled: { [weak column, weak task] shell in
            guard let task, task.isResident, !task.isClosing, column?.wakeTurn?.wokeAt == now else { return }
            shell.showToast("Codex in “\(task.title)” has the wake in its queue and hasn’t started it yet.")
        }) { request in
            // Codex can answer before the queue command returns, or accept it while Nirux quits.
            task.isTypingMessage = true
            task[keyPath: wake.slot] = next
            noteWent(wake, into: column, at: now, thread: request.thread)
            noteTalkTurn(wake, of: task, in: column, at: now, inputAt: column.pty?.lastUserInputAt)
            column.wakeWent(at: now, codexPrompt: request.message)
            saveState()
            updateSidebar()
        } done: { [weak self] outcome in
            guard let self else { return }
            task.isTypingMessage = false
            guard task.isResident, !task.isClosing else { return }
            if case .refused(let why) = outcome {
                takeBackWent(wake, of: task, at: now)
                if column.wakeTurn?.wokeAt == now { column.wakeTurn = nil }
                if task[keyPath: wake.slot] == next {
                    var retry = wake
                    retry.byUser = false
                    retry.failure = .init(at: now, why: why)
                    task[keyPath: wake.slot] = retry
                }
                showToast("Codex refused the wake for “\(task.title)”: \(why)", tone: .error)
            } else {
                task.wokeAt = wake.counted(in: task.wokeAt, at: now, timeZone: .current)
                if let merged { task.mergeTold = merged }
                if outcome == .unconfirmed {
                    showToast("Codex may have queued the wake for “\(task.title)”. Check its terminal before sending it again.")
                }
            }
            saveState()
            updateSidebar()
        }
    }

    /// The Codex or Antigravity conversation it belongs to resumes first. Its wake stays pending for its free prompt.
    private func startAgent(
        _ task: WorkspaceState, in worker: ColumnState, for wake: AgentWake, saying prompt: String, model: String?, now: TimeInterval, telling merged: Int?
    ) {
        guard let conversation = conversation(for: wake, in: task, worker: worker) else { return launch(nil) }
        let foreground = worker.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance
        resumingTasks.insert(task.id)
        Self.offMain(conversation.isMissing) { [self] missing in
            resumingTasks.remove(task.id)
            guard task[keyPath: wake.slot] == wake, worker.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance == foreground,
                  wake.byUser || wakeHold(of: task, now: Date().timeIntervalSince1970) == nil else { return }
            if missing, case .outcome = wake.talk {
                task[keyPath: wake.slot]?.byUser = false
                task[keyPath: wake.slot]?.failure = .init(at: now, why: wake.cli == .codex ? "The asking Codex thread’s conversation file is missing."
                    : "The asking Antigravity conversation’s file is missing.")
                saveState()
                updateSidebar()
                return
            }
            launch(missing ? nil : conversation.id)
        }

        func launch(_ session: String?) {
            let preparingQuestion = wake.cli == .codex && wake.talk != nil && session == nil
            let opening = preparingQuestion ? "A Nirux agent message is waiting. End this turn so Nirux can queue it in this conversation." : prompt
            if session == nil, !preparingQuestion {
                noteWent(wake, into: worker, at: now)
                noteTalkTurn(wake, of: task, in: worker, at: now, inputAt: nil)
            }
            resumeTask(task, with: TaskAgentChoice(agent: CodingAgent(wake.cli), model: model), freshStart: true,
                       wakeWorker: worker, session: session, opening: opening, openingSource: wake.cli == .claude ? noteContext(for: wake) : nil) {
                [weak self, weak task] message, failed in
                guard let self, let task else { return }
                if !failed, session != nil || preparingQuestion {
                    guard task[keyPath: wake.slot] == wake else { return }
                    if let session { task[keyPath: wake.slot]?.callerThread = .session(session) }
                    self.saveState()
                    self.checkAgentWakes()
                    return
                }
                let snapshot = ProcessSnapshot()
                let column = task.columns.first { $0 === worker && !$0.isClosing }
                if failed { self.takeBackWent(wake, of: task, at: now) } else { self.noteLaunched(wake, of: task, in: column, at: now) }
                guard task[keyPath: wake.slot] == wake else { return }
                if !failed {
                    task[keyPath: wake.slot] = wake.again(after: now, timeZone: .current)
                    task.wokeAt = wake.counted(in: task.wokeAt, at: now, timeZone: .current)
                    if let merged { task.mergeTold = merged }
                    if let column, let foreground = column.pty?.foregroundProcess(snapshot: snapshot), foreground.interactiveAgent?.wakeCLI == wake.cli {
                        self.noteOpened(on: task, in: column, foreground)
                    }
                } else if wake.byUser {
                    task[keyPath: wake.slot]?.byUser = false
                    self.showToast("“\(task.title)” didn't wake: \(message)", tone: .error)
                } else {
                    task[keyPath: wake.slot]?.failure = .init(at: Date().timeIntervalSince1970, why: message)
                }
                self.saveState()
                self.updateSidebar()
            }
        }
    }

    /// The conversation `wake` goes on in; nil to open a fresh one.
    private func conversation(
        for wake: AgentWake, in task: WorkspaceState, worker: ColumnState
    ) -> (id: String, isMissing: @Sendable () -> Bool)? {
        switch wake.cli {
        case .claude:
            return nil
        case .codex:
            guard let uuid = worker.agentUUID,
                  let file = codexConversation(for: wake, in: task, worker: uuid, environment: task.terminalEnvironment(agentUUID: uuid))
            else { return nil }
            return (file.session, { file.isMissing })
        case .agy:
            let noted: String? = if case .session(let id) = wake.callerThread { id } else { worker.lastAgyConversation }
            guard let id = noted, UUID(uuidString: id) != nil else { return nil }
            let file = AgyConversation.folder(home: sideEffects.homeDirectory()).appendingPathComponent(id + ".db").path
            return (id, { !FileManager.default.fileExists(atPath: file) })
        }
    }

    private func codexConversation(for wake: AgentWake, in task: WorkspaceState, worker: String, environment: [String: String]) -> AgentConversationFile? {
        let record: AgentSessionRecord?
        if case .session(let id) = wake.callerThread {
            record = sessionLedger.codexSession(id, in: task.id)
        } else {
            record = previousSession(of: task, agentUUID: wake.agentUUID ?? worker, agent: .codex)
        }
        guard let record else { return nil }
        let env = ProcessInfo.processInfo.environment.merging(environment) { _, launch in launch }
        return AgentConversationFile(agent: .codex, session: record.sessionID, recordedPath: record.transcriptPath,
                                     home: env["HOME"] ?? sideEffects.homeDirectory(), environment: env)
    }

    // MARK: Its row

    static let wakeNowTitle = "Wake Now"
    static let cancelWakeTitle = "Cancel Wake"

    /// ⌘P's, for the kept agent in front: Wake Now while a wake, a look or
    /// another agent's message is noted, or a turn the quit cut waits;
    /// Cancel Wake for a wake of its own.
    func wakePaletteActions(_ task: WorkspaceState) -> [PaletteAction] {
        let stamp = { (wake: AgentWake) in AgentWake.stamp(wake.at, timeZone: .current) }
        let wakeNow = { (subtitle: String) in
            Self.agentPaletteAction(icon: .symbol("sun.max"), title: Self.wakeNowTitle, subtitle: subtitle) { [weak self, weak task] in
                guard let self, let task else { return }
                self.wakeNow(task)
            }
        }
        // A cut turn goes first (`wakeNow`).
        let letGo = cutColumns(of: task).isEmpty ? nil : wakeNow("Let “\(task.title)” go on now")
        let now = Date().timeIntervalSince1970
        // A look goes now, and again on its rhythm; another agent's message goes now.
        let next = task.nextWake.map { wake in
            wakeNow(wake.talk.map { "Give “\(task.title)” its message from “\(otherAgent(of: $0))” now" }
                ?? wake.again(after: now, timeZone: .current).map { "“\(task.title)” looks now, then on \(stamp($0))" }
                ?? "Wake “\(task.title)” now, not on \(stamp(wake))")
        }
        let cancel = task.wake.map { own in
            Self.agentPaletteAction(
                icon: .symbol("moon.zzz"), title: Self.cancelWakeTitle, subtitle: "“\(task.title)” won't wake on \(stamp(own))"
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.cancelWake(of: task)
            }
        }
        return [letGo ?? next, cancel].compactMap { $0 }
    }

    /// Its next wake goes as soon as its prompt is free, whatever its time;
    /// a turn the quit cut goes first, whatever holds it.
    func wakeNow(_ task: WorkspaceState) {
        let cut = !cutColumns(of: task).isEmpty
        if goOn(task, byUser: true, now: Date().timeIntervalSince1970) { return }
        // The press was for the cut turn: the noted wake stays as it was.
        if cut {
            showToast(cutColumns(of: task).isEmpty ? "“\(task.title)” rests: another terminal runs its conversation."
                : "Nirux can't resume “\(task.title)” now: its task is on Nirux Cloud or switching CLI, or its conversation couldn't start.")
            return
        }
        guard let next = task.nextWake else { return }
        task[keyPath: next.slot]?.byUser = true
        saveState()
        updateSidebar()
        switch wake(task, now: Date().timeIntervalSince1970, snapshot: ProcessSnapshot(), userWakesOnly: true) {
        case .wait?:
            showToast("“\(task.title)” wakes once it rests: it is working, or its prompt holds a draft, a dialog or a question.")
        // Another agent's message goes once the other's tools list its answer.
        case nil where next.talk == nil || next.isDue(now: Date().timeIntervalSince1970):
            showToast("Nirux can't reach the \(next.cli.name) of “\(task.title)” now: it wakes once it can.")
        default:
            break
        }
    }

    /// Its own wake only: Stop Keeping an Eye ends its looks.
    func cancelWake(of task: WorkspaceState) {
        guard let wake = task.wake else { return }
        task.wake = nil
        saveState()
        updateSidebar()
        let name = Self.bannerName(of: task)
        presentUndo("“\(name)” won’t wake on \(AgentWake.stamp(wake.at, timeZone: .current))") { [weak self, weak task] in
            guard let self else { return }
            // Still open and kept, and no wake noted since.
            guard let task, task.isResident, !task.isClosing, task.wake == nil, self.workspaces.contains(where: { $0 === task }) else {
                return self.showToast(Self.nothingUndone(name))
            }
            task.wake = wake
            self.saveState()
            self.updateSidebar()
        }
    }
}

private extension ColumnState {
    func wakeThread(snapshot: ProcessSnapshot) -> String? {
        if let paused = deferredAgent?.launch { return paused.agent == .claude ? nil : paused.sessionID }
        guard let front = pty?.foregroundProcess(snapshot: snapshot) else { return nil }
        switch front.interactiveAgent {
        case .codex: return provenCodexSessionID(of: front)
        case .agy: return endedUnnamedTurn(front.instance) ? nil : boundAgySessionID(of: front.instance) ?? AgyLaunch.resumedConversation(in: front.arguments)
        default: return nil
        }
    }
}

extension AgentWake {
    /// Where its task notes it: another agent's message in its message, a
    /// look in its watch, else its own wake.
    @MainActor var slot: ReferenceWritableKeyPath<WorkspaceState, AgentWake?> {
        talk != nil ? \.message : every == nil ? \.wake : \.watch
    }
}
