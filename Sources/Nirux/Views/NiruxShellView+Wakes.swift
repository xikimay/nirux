import AppKit
import NiruxCore

/// A kept agent's wake (`AgentWake`): wake_me notes it, the minute's
/// check writes it into its Claude's prompt once due, its row offers Wake
/// Now and Cancel Wake.
extension NiruxShellView {
    // MARK: wake_me

    func noteWake(_ arguments: [String: Any], from caller: WorkspaceState, agentUUID: String, answer: LeadAnswer) {
        guard caller.isResident else {
            return answer("Only a task the user keeps as an agent has wakes: they keep it with Promote to Agent… on its row. "
                + "Nothing was noted.", true)
        }
        guard !caller.startedOutsideNirux else {
            return answer("This workspace was opened by a link from outside Nirux: its agents can't note wakes.", true)
        }
        guard caller.columns.first(where: { $0.agentUUID == agentUUID })?.pty?
            .foregroundProcess(snapshot: ProcessSnapshot())?.interactiveAgent == .claude else {
            return answer("Nirux wakes Claude Code agents only, for now. Nothing was noted.", true)
        }
        let now = Date().timeIntervalSince1970
        let zone = TimeZone.current
        let reason = arguments["reason"] as? String ?? ""
        switch AgentWake.noted(at: arguments["at"] as? String ?? "", reason: reason, now: now, timeZone: zone, agentUUID: agentUUID) {
        case .failure(let refusal):
            answer(refusal.message(now: now, timeZone: zone), true)
        case .success(let wake):
            let replaced = caller.wake
            caller.wake = wake
            saveState()
            updateSidebar()
            var said = "Noted: Nirux wakes you on \(AgentWake.stamp(wake.at, timeZone: zone)) (\(zone.identifier)) for: \(wake.reason)."
            if let replaced { said += " It replaces your wake of \(AgentWake.stamp(replaced.at, timeZone: zone)): one at a time." }
            if isOverBudget(caller) {
                said += " This task is past its space's week budget: the wake waits until the user lets it go on, or the week's spend falls."
            }
            answer(said, false)
        }
    }

    // MARK: Writing it

    /// Each kept agent's wake that is due, written: once a minute, after a
    /// turn ends. Nothing is read while none is due, and none goes by
    /// itself before the first usage report tells the week budget.
    func checkAgentWakes(now: TimeInterval = Date().timeIntervalSince1970, snapshot: () -> ProcessSnapshot = { ProcessSnapshot() }) {
        let budgetKnown = usageMonitor?.report != nil
        let due = workspaces.filter { task in
            task.isResident && task.wake.map { $0.isDue(now: now) && ($0.byUser || budgetKnown) } == true
        }
        guard !due.isEmpty else { return }
        let snapshot = snapshot()
        for task in due { wake(task, now: now, snapshot: snapshot) }
    }

    /// What `task`'s wake does now, done; nil when it isn't due, or its
    /// Claude can't be read or reached now.
    @discardableResult
    func wake(_ task: WorkspaceState, now: TimeInterval, snapshot: ProcessSnapshot) -> AgentWake.Step? {
        guard let wake = task.wake, wake.isDue(now: now), let target = wakeTarget(task, wake: wake, snapshot: snapshot, now: now) else { return nil }
        let step = wake.step(target.agent, now: now)
        switch step {
        case .write(fresh: true, _):
            guard target.isWorker else {
                failed(wake, of: task, why: "Only the task's worker terminal can start a new Claude.")
                break
            }
            startAfresh(task, for: wake, saying: wake.prompt(now: now, timeZone: .current), model: target.model)
        case .write(fresh: false, _):
            guard let claude = target.foreground else { break }
            type(wake, saying: wake.prompt(now: now, timeZone: .current), into: target.column, of: task, keepingInFront: claude.instance, now: now)
        case .resume:
            resumeDeferredAgent(target.column, in: task)
            updateSidebar()
        case .spent:
            task.wake = nil
            saveState()
            updateSidebar()
        case .sleep, .retryLater, .hold, .wait, .waitForClaude:
            break
        }
        return step
    }

    private struct WakeTarget {
        let column: ColumnState
        /// Its column is the task's worker, the only one a new Claude starts
        /// in (`resumeTask` restarts that one).
        let isWorker: Bool
        /// Its `claude`, running.
        let foreground: ForegroundProcess?
        /// The model its Claude runs, or ran.
        let model: String?
        let agent: AgentWake.Agent
    }

    /// The column a wake goes to: the one that noted it, else the task's
    /// worker; without `snapshot` (its row), its only terminal.
    func wakeColumn(_ task: WorkspaceState, wake: AgentWake, snapshot: ProcessSnapshot?) -> ColumnState? {
        let terminals = task.columns.filter { $0.pty != nil && !$0.isClosing }
        if let uuid = wake.agentUUID, let noted = terminals.first(where: { $0.agentUUID == uuid }) { return noted }
        guard let snapshot else { return terminals.count == 1 ? terminals.first : nil }
        return taskWorker(task, snapshot: snapshot)
    }

    /// Its column as a wake reads it: nil while its task switches CLI or
    /// runs on Nirux Cloud, its terminal starts, or another agent runs
    /// there. Cold as the Lead's rule reads it (`ColdLead`).
    private func wakeTarget(_ task: WorkspaceState, wake: AgentWake, snapshot: ProcessSnapshot, now: TimeInterval) -> WakeTarget? {
        guard !snapshot.isEmpty, !task.isClosing, !task.isInactive, !resumingTasks.contains(task.id), !cloudHolds(task),
              let column = wakeColumn(task, wake: wake, snapshot: snapshot), !column.isRestartingShell, let pty = column.pty
        else { return nil }
        let overBudget = isOverBudget(task)
        let isWorker = taskWorker(task, snapshot: snapshot) === column
        let latest = usageMonitor?.report?.latestSessions[task.id]
        let spaceAllows = { SpaceDefaultsStore.defaults(forSpace: task.profileID).leadStartsFreshWhenCold }
        if let paused = column.deferredAgent?.launch {
            guard paused.agent == .claude else { return nil }
            let cold = isWorker && ColdLead.startsFresh(
                latest: latest, sessionID: paused.sessionID, runningSince: 0, now: now, spaceAllows: spaceAllows(), holdings: LeadHoldings()
            )
            return WakeTarget(column: column, isWorker: isWorker, foreground: nil, model: paused.model, agent: .init(terminal: .paused, overBudget: overBudget, startsFresh: cold))
        }
        if pty.hasExited {
            return WakeTarget(column: column, isWorker: isWorker, foreground: nil, model: nil, agent: .init(terminal: .exited, overBudget: overBudget, startsFresh: true))
        }
        guard let foreground = pty.foregroundProcess(snapshot: snapshot) else { return nil }
        switch column.runningOrDeferredAgent(snapshot: snapshot) {
        case nil:
            return WakeTarget(column: column, isWorker: isWorker, foreground: nil, model: nil, agent: .init(terminal: .shell, overBudget: overBudget, startsFresh: true))
        case .claude? where foreground.interactiveAgent == .claude:
            break
        default:
            return nil
        }
        // A question to the user stays on top: the wake waits for its answer.
        let free = pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: snapshot) == nil
            && pty.agentQuestion(foreground: foreground) == nil
        // Read only at a free prompt, which holds nothing: no turn, dialog, question or draft.
        let cold = free && isWorker && ColdLead.startsFresh(
            latest: latest, sessionID: column.claudeSessionID(of: foreground), runningSince: foreground.instance.startedAt, now: now,
            spaceAllows: spaceAllows(), holdings: LeadHoldings()
        )
        let terminal = AgentWake.Agent.Terminal.claude(promptFree: free, openedOnTheWake: wake.opens(foreground.arguments, timeZone: .current))
        return WakeTarget(
            column: column, isWorker: isWorker, foreground: foreground, model: AgentModels.launchModel(arguments: foreground.arguments),
            agent: .init(terminal: terminal, overBudget: overBudget, startsFresh: cold)
        )
    }

    /// Typed as a Mission's message is; the wake is spent once it starts,
    /// back when none of it went in.
    private func type(
        _ wake: AgentWake, saying prompt: String, into column: ColumnState, of task: WorkspaceState, keepingInFront process: ProcessInstance,
        now: TimeInterval
    ) {
        guard let pty = column.pty, let paste = TypedPromptSanitizer.bracketedPaste(for: prompt) else { return }
        task.wake = nil
        saveState()
        updateSidebar()
        typeMissionPrompt(paste, into: pty, keepingInFront: process) { [weak self, weak task] typed in
            guard let self, let task else { return }
            if typed == .left, task.isResident, task.wake == nil {
                task.wake = wake
                self.saveState()
                self.updateSidebar()
            }
            self.reportUnsent(typed, what: "its wake", for: task.title, telling: nil)
        }
        missionWaits.noteTyped(into: column, at: now)
    }

    /// Its Claude in a new conversation that opens on the wake. A failure
    /// stays on the wake, which tries again later (`AgentWake.retryAfter`)
    /// unless a Claude opened on it by then; Wake Now's says why and lets
    /// the wake wait for its time again.
    private func startAfresh(_ task: WorkspaceState, for wake: AgentWake, saying prompt: String, model: String?) {
        resumeTask(task, with: TaskAgentChoice(agent: .claude, model: model), freshStart: true, opening: prompt) { [weak self, weak task] message, failed in
            guard let self, let task, task.wake == wake else { return }
            guard failed else {
                task.wake = nil
                self.saveState()
                self.updateSidebar()
                return
            }
            self.failed(wake, of: task, why: message)
        }
    }

    /// Wake Now's failure says why and lets the wake wait for its time
    /// again; the wake's own stays on it, tried again `retryAfter` later.
    private func failed(_ wake: AgentWake, of task: WorkspaceState, why: String) {
        if wake.byUser {
            task.wake?.byUser = false
            showToast("“\(task.title)” didn't wake: \(why)", tone: .error)
        } else {
            task.wake?.failure = .init(at: Date().timeIntervalSince1970, why: why)
        }
        saveState()
        updateSidebar()
    }

    // MARK: Its row

    static let wakeNowTitle = "Wake Now"
    static let cancelWakeTitle = "Cancel Wake"

    /// ⌘P's, for the kept agent in front while a wake is noted.
    func wakePaletteActions(_ task: WorkspaceState) -> [PaletteAction] {
        guard let wake = task.wake else { return [] }
        let noted = AgentWake.stamp(wake.at, timeZone: .current)
        return [
            PaletteAction(
                icon: .symbol("sun.max"), title: Self.wakeNowTitle, subtitle: "Wake “\(task.title)” now, not on \(noted)", shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.wakeNow(task)
            },
            PaletteAction(
                icon: .symbol("moon.zzz"), title: Self.cancelWakeTitle, subtitle: "“\(task.title)” won't wake on \(noted)", shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.cancelWake(of: task)
            }
        ]
    }

    /// Its wake goes as soon as its prompt is free, whatever its time.
    func wakeNow(_ task: WorkspaceState) {
        guard task.wake != nil else { return }
        task.wake?.byUser = true
        saveState()
        updateSidebar()
        switch wake(task, now: Date().timeIntervalSince1970, snapshot: ProcessSnapshot()) {
        case .wait?:
            showToast("“\(task.title)” wakes once it rests: it is working, or its prompt holds a draft, a dialog or a question.")
        case nil:
            showToast("Nirux can't reach the Claude of “\(task.title)” now: it wakes once it can.", tone: .error)
        default:
            break
        }
    }

    func cancelWake(of task: WorkspaceState) {
        guard task.wake != nil else { return }
        task.wake = nil
        saveState()
        updateSidebar()
    }
}
