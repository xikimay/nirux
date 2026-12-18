import AppKit

// MARK: - Going on with the other agent at a plan limit

extension NiruxShellView {
    private var planStandings: [PlanStanding] { usageWindowQuota?()?.standings ?? [] }

    /// The terminal a handoff restarts, what it would do there and whether
    /// it may now: for the Lead or a task's worker on this Mac.
    private func quotaHandoff(
        of workspace: WorkspaceState, snapshot: ProcessSnapshot
    ) -> (handoff: QuotaHandoff, column: ColumnState, moment: QuotaHandoffMoment)? {
        guard !snapshot.isEmpty, !workspace.isResident, !workspace.isClosing, !workspace.isInactive, !workspace.isStarting,
              !resumingTasks.contains(workspace.id), !cloudHolds(workspace),
              let column = workspace.isLead ? workspace.leadTerminal : taskWorker(workspace, snapshot: snapshot),
              workspace.isLead || Self.isTask(workspace) else { return nil }
        let moment = Self.handoffMoment(of: column, snapshot: snapshot)
        let source: CodingAgent?
        switch (moment, quotaHandoffs[workspace.id]) {
        case (.gone, .failed(let handoff)?): source = handoff.from
        case (.gone, _): source = nil
        default: source = column.pty?.runningAgent(snapshot: snapshot)
        }
        return source.flatMap { QuotaHandoff(from: $0, standings: planStandings) }.map { ($0, column, moment) }
    }

    /// Whether `column`'s agent can be replaced now, as its hooks (Claude)
    /// or its own status (Codex) say. One that says nothing is busy.
    static func handoffMoment(of column: ColumnState, snapshot: ProcessSnapshot) -> QuotaHandoffMoment {
        guard !snapshot.isEmpty, !column.isRestartingShell, let pty = column.pty else { return .busy }
        guard let agent = pty.runningAgent(snapshot: snapshot) else { return .gone }
        guard let foreground = pty.foregroundProcess(snapshot: snapshot), foreground.interactiveAgent == agent else { return .busy }
        let interrupted: Bool
        switch agent {
        case .claude:
            guard pty.agentReportsHooks(since: foreground.instance.startedAt), !pty.agentHasBackgroundWork else { return .busy }
            interrupted = pty.agentTurnFailure != nil
            switch pty.agentHold {
            case .waitsOnUser(.askedInReply?)?: return pty.hasPromptDraft ? .draft : .asked
            case .waitsOnUser(.apiError?)? where interrupted: break
            case .draft?: return .draft
            case .working?, .waitsOnUser?, .verdict?: return .busy
            case nil: break
            }
        case .codex:
            switch pty.programStatus(of: foreground)?.state {
            case .working?, .blocked?, nil: return .busy
            case .error?: interrupted = true
            case .idle?, .done?: interrupted = false
            }
        default:
            return .busy
        }
        return pty.hasPromptDraft ? .draft : .atRest(interrupted: interrupted)
    }

    func handoffOffer(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> SidebarHandoffOffer? {
        if case .queued(let handoff, _)? = quotaHandoffs[workspace.id] {
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: .queued)
        }
        guard planStandings.contains(where: \.isInTrouble), let (handoff, _, moment) = quotaHandoff(of: workspace, snapshot: snapshot)
        else { return nil }
        let step: SidebarHandoffOffer.Step
        switch moment {
        case .busy where workspace.isLead: return nil
        case _ where workspace.isLead: step = .lead
        case .busy: step = .atTurnEnd
        case .gone: step = .retry
        case .atRest, .asked, .draft: step = .now
        }
        return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: step)
    }

    /// The row's: on the task on screen, one the limit cut short, or one
    /// whose handoff is on its way.
    func rowHandoffOffer(of workspace: WorkspaceState, isActive: Bool, snapshot: ProcessSnapshot) -> SidebarHandoffOffer? {
        guard isActive || quotaHandoffs[workspace.id] != nil || workspace.columns.contains(where: { $0.pty?.agentTurnFailure?.isRateLimit == true })
        else { return nil }
        return handoffOffer(of: workspace, snapshot: snapshot)
    }

    /// The row's button: go on with the other agent now, at the turn's end
    /// while it works, or no longer.
    func takeQuotaHandoff(of workspace: WorkspaceState) {
        defer { updateSidebar() }
        if case .queued? = quotaHandoffs[workspace.id] {
            quotaHandoffs[workspace.id] = nil
            return
        }
        guard AgentHookCenter.shared.drain() else { return showToast(Self.hooksStillComing) }
        guard let (handoff, column, moment) = quotaHandoff(of: workspace, snapshot: ProcessSnapshot()) else {
            return showToast("This switch no longer applies.")
        }
        let name = QuotaHandoff.name(handoff.to)
        switch moment {
        case .draft:
            showToast("“\(workspace.title)” has an unsent draft. Send or clear it, then continue with \(name).", tone: .error)
        case .busy where workspace.isLead:
            showToast("The Lead is working. Continue with \(name) once its turn ends.")
        case .busy:
            compactsAtTurnEnd[column.id] = nil
            quotaHandoffs[workspace.id] = .queued(handoff, column: column.id)
        case _ where workspace.isLead:
            leadHandover(workspace) { [weak self, weak column] handover in
                self?.requestRestartLead(spaceID: workspace.profileID, agent: handoff.to, handover: handover) {
                    column.map { Self.handoffMoment(of: $0, snapshot: ProcessSnapshot()).allowsUser } ?? false
                }
            }
        case .atRest, .asked, .gone:
            startHandoff(handoff, of: workspace, column: column, moment: moment, byUser: true)
        }
    }

    /// Each queued handoff whose agent rests starts once; then the tasks a
    /// full limit cut short go on by themselves where their space says so.
    /// A pass without the process table decides nothing.
    func runQuotaHandoffs(snapshot: ProcessSnapshot, now: TimeInterval) {
        guard !snapshot.isEmpty else { return }
        for (taskID, progress) in quotaHandoffs {
            guard let task = workspaces.first(where: { $0.id == taskID }) else {
                quotaHandoffs[taskID] = nil
                continue
            }
            switch progress {
            case .failed:
                // An agent runs there again, or the limit is behind.
                if !resumingTasks.contains(taskID), quotaHandoff(of: task, snapshot: snapshot)?.moment != .gone { quotaHandoffs[taskID] = nil }
            case .queued(let handoff, let columnID):
                runQueued(handoff, of: task, columnID: columnID, snapshot: snapshot)
            }
        }
        guard !handoffSpaces.isEmpty, planStandings.contains(where: { $0.outlook == .out }) else { return }
        for task in workspaces where handoffSpaces.contains(task.profileID) && !task.isLead && !task.usesChrome && quotaHandoffs[task.id] == nil {
            guard let (handoff, column, moment) = quotaHandoff(of: task, snapshot: snapshot), handoff.isCertain,
                  moment == .atRest(interrupted: true), column.pty?.wasCutByPlanLimit(snapshot: snapshot) == true,
                  hooksReadBeforeTyping(), MissionEventCenter.shared.drain(),
                  quotaHandoffLog.take(handoff, taskID: task.id, now: now) else { continue }
            startHandoff(handoff, of: task, column: column, moment: moment, byUser: false)
        }
    }

    private func runQueued(_ handoff: QuotaHandoff, of task: WorkspaceState, columnID: UUID, snapshot: ProcessSnapshot) {
        let column = taskWorker(task, snapshot: snapshot).flatMap { $0.id == columnID ? $0 : nil }
        let moment = column.map { Self.handoffMoment(of: $0, snapshot: snapshot) } ?? .gone
        switch QueuedHandoff.of(moment, to: handoff.to, isOpen: QuotaHandoff.isOpen(handoff.to, standings: planStandings)) {
        case .wait:
            return
        case .drop:
            quotaHandoffs[task.id] = nil
        case .yield(let reason):
            quotaHandoffs[task.id] = nil
            showToast("“\(task.title)” didn’t switch to \(QuotaHandoff.name(handoff.to)): \(reason).")
        case .start:
            // Out of the queue first: a hook read now may pass here again.
            quotaHandoffs[task.id] = nil
            guard hooksReadBeforeTyping(), MissionEventCenter.shared.drain() else {
                quotaHandoffs[task.id] = .queued(handoff, column: columnID)
                return
            }
            if let column { startHandoff(handoff, of: task, column: column, moment: moment, byUser: true) }
        }
    }

    private func startHandoff(_ handoff: QuotaHandoff, of task: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment, byUser: Bool) {
        compactsAtTurnEnd[column.id] = nil
        quotaHandoffs[task.id] = nil
        let (from, to) = (QuotaHandoff.name(handoff.from), QuotaHandoff.name(handoff.to))
        let cut = moment == .atRest(interrupted: true) || moment == .gone
        let notes = cut ? ["\(from) stopped mid-turn: its last command may have run or not. Check its effects before you run anything again."] : []
        resumeTask(task, with: TaskAgentChoice(agent: handoff.to, model: nil), notes: notes, stillAllowed: { [weak self, weak column] in
            guard let self, let column else { return false }
            let moment = Self.handoffMoment(of: column, snapshot: ProcessSnapshot())
            guard moment != .gone, !column.isRestartingShell else { return true }
            return (byUser ? moment.allowsUser : moment == .atRest(interrupted: true))
                && QuotaHandoff.isOpen(handoff.to, standings: planStandings)
        }) { [weak self, weak task, weak column] message, failed in
            guard let self, let task else { return }
            if failed {
                if let column, Self.handoffMoment(of: column, snapshot: ProcessSnapshot()) == .gone { quotaHandoffs[task.id] = .failed(handoff) }
            } else if byUser {
                handoffChoices[task.profileID] = handoff
            }
            let back = handoff.resetsAt.map { " \(from) is back " + ClaudeUsageLimits.atClockText($0, now: Date().timeIntervalSince1970, calendar: .current) + "." }
            showToast(failed ? message : "“\(task.title)” continues with \(to) in a new conversation.\(back ?? "")", tone: failed ? .error : .info)
            updateSidebar()
        }
    }

    /// What `agent`, the space's default, gives way to for a new task: the
    /// other one while its limit is full, where the space continues by itself
    /// or the user just did there. Never written to the space's defaults.
    func taskAgent(standingInFor agent: CodingAgent, inSpace spaceID: String, defaults: SpaceDefaults) -> CodingAgent {
        guard let handoff = QuotaHandoff(from: agent, standings: planStandings), handoff.isCertain,
              defaults.continuesAtPlanLimit || handoffChoices[spaceID]?.isSameWindow(as: handoff) == true else { return agent }
        return handoff.to
    }
}

private extension QuotaHandoffMoment {
    /// A question its turn ended on is in the handover: the user, who sees
    /// it, may still move on.
    var allowsUser: Bool {
        switch self {
        case .atRest, .asked: true
        case .busy, .draft, .gone: false
        }
    }
}
