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
        switch AgentWake.noted(at: arguments["at"] as? String ?? "", reason: reason, now: now, timeZone: zone) {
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
    /// turn ends.
    func checkAgentWakes(now: TimeInterval = Date().timeIntervalSince1970) {
        let snapshot = ProcessSnapshot()
        for task in workspaces where task.isResident && task.wake != nil {
            wake(task, now: now, snapshot: snapshot, byUser: false)
        }
    }

    /// What `task`'s wake does now, done; nil when its Claude can't be
    /// read or reached now. `byUser`: Wake Now.
    @discardableResult
    func wake(_ task: WorkspaceState, now: TimeInterval, snapshot: ProcessSnapshot, byUser: Bool) -> AgentWake.Step? {
        guard let wake = task.wake, let target = wakeTarget(task, snapshot: snapshot, now: now) else { return nil }
        let step = wake.step(target.agent, now: now, byUser: byUser)
        guard case .write(let fresh, _) = step else { return step }
        let prompt = wake.prompt(now: now, byUser: byUser, timeZone: .current)
        if fresh {
            startAfresh(task, for: wake, saying: prompt, model: target.foreground.flatMap { AgentModels.launchModel(arguments: $0.arguments) })
        } else if let claude = target.foreground {
            type(wake, saying: prompt, into: target.column, of: task, keepingInFront: claude.instance, now: now)
        }
        return step
    }

    private struct WakeTarget {
        let column: ColumnState
        /// Its `claude`, running.
        let foreground: ForegroundProcess?
        let agent: AgentWake.Agent
    }

    /// The task's worker as a wake reads it: nil while its task switches
    /// CLI or runs on Nirux Cloud, its terminal starts, or another agent or
    /// a program runs there.
    private func wakeTarget(_ task: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval) -> WakeTarget? {
        guard !snapshot.isEmpty, !task.isClosing, !task.isInactive, !resumingTasks.contains(task.id), !cloudHolds(task),
              let column = taskWorker(task, snapshot: snapshot), !column.isRestartingShell, let pty = column.pty
        else { return nil }
        let foreground = pty.foregroundProcess(snapshot: snapshot)
        let running = column.runningOrDeferredAgent(snapshot: snapshot)
        let defaults = SpaceDefaultsStore.defaults(forSpace: task.profileID)
        // No claude to type into: one waits to be resumed, or its terminal
        // is back at its shell.
        if column.isAwaitingResume || pty.hasExited || (running == nil && foreground.map { $0.instance.pid == pty.shellPID } == true) {
            guard running == nil || running == .claude else { return nil }
            let agent = AgentWake.Agent(
                promptFree: false, needsLaunch: true, restingSince: nil, overBudget: isOverBudget(task),
                startsFreshWhenCold: defaults.leadStartsFreshWhenCold
            )
            return WakeTarget(column: column, foreground: nil, agent: agent)
        }
        guard running == .claude, let claude = foreground, claude.interactiveAgent == .claude else { return nil }
        // A question to the user stays on top: the wake waits for its answer.
        let free = pty.missionPromptRefusal(runningSince: Date().timeIntervalSince1970, snapshot: snapshot) == nil
            && pty.agentQuestion(foreground: claude) == nil
        let latest = usageMonitor?.report?.latestSessions[task.id]
        let lastResponse = column.claudeSessionID(of: claude).flatMap { session in
            latest.flatMap { $0.key == UsageSessionKey(.claude, session) ? $0.lastResponseAt : nil }
        }
        let agent = AgentWake.Agent(
            promptFree: free, needsLaunch: false, restingSince: max(lastResponse ?? 0, claude.instance.startedAt),
            overBudget: isOverBudget(task), startsFreshWhenCold: defaults.leadStartsFreshWhenCold
        )
        return WakeTarget(column: column, foreground: claude, agent: agent)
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

    /// Its Claude in a new conversation that opens on the wake; a failure
    /// stays on the wake, which tries again later (`AgentWake.retryAfter`).
    private func startAfresh(_ task: WorkspaceState, for wake: AgentWake, saying prompt: String, model: String?) {
        resumeTask(task, with: TaskAgentChoice(agent: .claude, model: model), freshStart: true, opening: prompt) { [weak self, weak task] message, failed in
            guard let self, let task, task.wake?.at == wake.at, task.wake?.reason == wake.reason else { return }
            task.wake = failed ? AgentWake(at: wake.at, reason: wake.reason, failure: .init(at: Date().timeIntervalSince1970, why: message)) : nil
            self.saveState()
            self.updateSidebar()
        }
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

    func wakeNow(_ task: WorkspaceState) {
        switch wake(task, now: Date().timeIntervalSince1970, snapshot: ProcessSnapshot(), byUser: true) {
        case .write?:
            return
        case .wait?:
            showToast("“\(task.title)” is working, or its prompt holds a draft, a dialog or a question: Wake Now once it rests.")
        default:
            showToast("Nirux can't reach the Claude of “\(task.title)” now: its wake stays noted.", tone: .error)
        }
    }

    func cancelWake(of task: WorkspaceState) {
        guard task.wake != nil else { return }
        task.wake = nil
        saveState()
        updateSidebar()
    }
}
