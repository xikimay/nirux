import AppKit

// MARK: - Going on with the other agent at a plan limit

extension NiruxShellView {
    private var planStandings: [PlanStanding] { usageWindowQuota?()?.standings ?? [] }

    /// The terminal a handoff restarts: the Lead's, or a task's worker's on
    /// this Mac.
    private func handoffColumn(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> ColumnState? {
        guard !snapshot.isEmpty, !workspace.isResident, !workspace.isClosing, !workspace.isInactive, !workspace.isStarting,
              !resumingTasks.contains(workspace.id), !cloudHolds(workspace), workspace.isLead || Self.isTask(workspace) else { return nil }
        return workspace.isLead ? workspace.leadTerminal : taskWorker(workspace, snapshot: snapshot)
    }

    /// What a handoff would do there, and whether it may now.
    private func quotaHandoff(
        of workspace: WorkspaceState, snapshot: ProcessSnapshot
    ) -> (handoff: QuotaHandoff, column: ColumnState, moment: QuotaHandoffMoment)? {
        guard let column = handoffColumn(of: workspace, snapshot: snapshot) else { return nil }
        let moment = Self.handoffMoment(of: column, snapshot: snapshot)
        let source: CodingAgent?
        switch (moment, quotaHandoffs[workspace.id]) {
        case (.gone, .failed(let handoff, _)?): source = handoff.from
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
            guard pty.agentReportsHooks(since: foreground.instance.startedAt) else { return .busy }
            interrupted = pty.agentTurnFailure != nil
            switch pty.agentHold {
            case .waitsOnUser(.askedInReply?)?: return pty.hasPromptDraft ? .draft : .asked
            case .waitsOnUser(.apiError?)? where interrupted: break
            case .draft?: return .draft
            case .working?, .waitsOnUser?, .verdict?: return .busy
            case nil: break
            }
            if !pty.hasPromptDraft, pty.agentHasBackgroundWork(of: foreground.instance) { return .background(interrupted: interrupted) }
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
        if case .queued(let handoff, let columnID, _)? = quotaHandoffs[workspace.id] {
            let column = workspace.columns.first { $0.id == columnID }
            let hasDraft = column.map { Self.handoffMoment(of: $0, snapshot: snapshot) } == .draft
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: hasDraft ? .queuedOnDraft : .queued)
        }
        guard planStandings.contains(where: \.isInTrouble), let (handoff, _, moment) = quotaHandoff(of: workspace, snapshot: snapshot)
        else { return nil }
        let step: SidebarHandoffOffer.Step
        switch moment {
        case .busy where workspace.isLead: return nil
        case _ where workspace.isLead: step = .lead
        case .busy: step = .atTurnEnd
        case .gone: step = .retry
        case .background: step = .background
        case .draft: step = .afterDraft
        case .atRest, .asked: step = .now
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

    /// Does what the button showed: goes on with the other agent now, at the
    /// turn's end while it works, once its draft is sent, or no longer.
    /// Nothing once the task moved on.
    func takeQuotaHandoff(_ pressed: SidebarHandoffOffer, of workspace: WorkspaceState) {
        defer { updateSidebar() }
        if pressed.step.isQueued {
            if case .queued? = quotaHandoffs[workspace.id] { quotaHandoffs[workspace.id] = nil }
            return
        }
        guard AgentHookCenter.shared.drain() else { return showToast(Self.hooksStillComing) }
        let snapshot = ProcessSnapshot()
        guard let offer = handoffOffer(of: workspace, snapshot: snapshot), offer.step == pressed.step, offer.handoff.to == pressed.handoff.to,
              let (handoff, column, moment) = quotaHandoff(of: workspace, snapshot: snapshot) else {
            return showToast("“\(workspace.title)” just changed. Check it, then try again.")
        }
        let name = QuotaHandoff.name(handoff.to)
        let now = Date().timeIntervalSince1970
        switch moment {
        case .draft where workspace.isLead:
            showToast("The Lead has an unsent draft. Send it, then continue with \(name).", tone: .error)
        case .busy where workspace.isLead:
            showToast("The Lead is working. Continue with \(name) once its turn ends.")
        case .busy, .draft:
            compactsAtTurnEnd[column.id] = nil
            quotaHandoffs[workspace.id] = .queued(handoff, column: column.id, since: now)
        case _ where workspace.isLead:
            leadHandover(workspace) { [weak self, weak column] handover in
                self?.requestRestartLead(spaceID: workspace.profileID, agent: handoff.to, handover: handover) {
                    column.map { Self.handoffMoment(of: $0, snapshot: ProcessSnapshot()).allowsUser } ?? false
                }
            }
        case .atRest, .background, .asked, .gone:
            startHandoff(handoff, of: workspace, column: column, moment: moment, since: now, byUser: true)
        }
    }

    /// Each queued handoff whose agent rests starts once; then the tasks a
    /// full limit cut short go on by themselves where their space says so.
    /// A pass without the process table decides nothing.
    func runQuotaHandoffs(snapshot: ProcessSnapshot, now: TimeInterval) {
        guard !snapshot.isEmpty else { return }
        // Starting one may run a pass that settles the next ones.
        for (taskID, progress) in quotaHandoffs where quotaHandoffs[taskID] == progress && !resumingTasks.contains(taskID) {
            guard let task = workspaces.first(where: { $0.id == taskID }) else {
                quotaHandoffs[taskID] = nil
                continue
            }
            switch progress {
            case .failed:
                // An agent runs there again, or the limit is behind.
                if quotaHandoff(of: task, snapshot: snapshot)?.moment != .gone { quotaHandoffs[taskID] = nil }
            case .queued(let handoff, let columnID, let since):
                runQueued(handoff, of: task, columnID: columnID, since: since, snapshot: snapshot, now: now)
            }
        }
        guard !handoffSpaces.isEmpty, planStandings.contains(where: { $0.outlook == .out }) else { return }
        for task in workspaces where handoffSpaces.contains(task.profileID) && !task.isLead && !task.usesChrome && quotaHandoffs[task.id] == nil {
            guard let (handoff, column, moment) = quotaHandoff(of: task, snapshot: snapshot), handoff.isCertain, moment == .atRest(interrupted: true),
                  let hadRoomAt = planStandings.first(where: { $0.agent == handoff.from })?.hadRoomAt,
                  column.pty?.wasCutByPlanLimit(hadRoomAt: hadRoomAt, snapshot: snapshot) == true,
                  hooksReadBeforeTyping(), MissionEventCenter.shared.drain(),
                  quotaHandoffLog.take(handoff, taskID: task.id, now: now) else { continue }
            startHandoff(handoff, of: task, column: column, moment: moment, since: now, byUser: false)
        }
    }

    private func runQueued(
        _ handoff: QuotaHandoff, of task: WorkspaceState, columnID: UUID, since: TimeInterval, snapshot: ProcessSnapshot, now: TimeInterval
    ) {
        let column = handoffColumn(of: task, snapshot: snapshot).flatMap { $0.id == columnID ? $0 : nil }
        // Another switch may have put another agent there meanwhile.
        let runsIt = column?.pty?.runningAgent(snapshot: snapshot) == handoff.from
        let moment = runsIt ? column.map { Self.handoffMoment(of: $0, snapshot: snapshot) } ?? .gone : .gone
        let yield = { [self] (reason: String) in
            quotaHandoffs[task.id] = nil
            showToast("“\(task.title)” didn’t switch to \(QuotaHandoff.name(handoff.to)): \(reason).")
        }
        if moment != .gone, column?.pty?.agentChangedConversation(since: since, snapshot: snapshot) == true {
            return yield("its conversation changed")
        }
        switch QueuedHandoff.of(moment, handoff, standings: planStandings, now: now) {
        case .wait:
            return
        case .drop:
            quotaHandoffs[task.id] = nil
        case .yield(let reason):
            yield(reason)
        case .start:
            // Out of the queue first: a hook read now may pass here again.
            quotaHandoffs[task.id] = nil
            guard hooksReadBeforeTyping(), MissionEventCenter.shared.drain() else {
                quotaHandoffs[task.id] = .queued(handoff, column: columnID, since: since)
                return
            }
            if let column { startHandoff(handoff, of: task, column: column, moment: moment, since: since, byUser: true) }
        }
    }

    private func startHandoff(
        _ handoff: QuotaHandoff, of task: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment, since: TimeInterval, byUser: Bool
    ) {
        compactsAtTurnEnd[column.id] = nil
        let (from, to) = (QuotaHandoff.name(handoff.from), QuotaHandoff.name(handoff.to))
        let cut = [.atRest(interrupted: true), .background(interrupted: true), .gone].contains(moment)
        let notes = cut ? ["\(from) stopped mid-turn: its last command may have run or not. Check its effects before you run anything again."] : []
        resumeTask(task, with: TaskAgentChoice(agent: handoff.to, model: nil), notes: notes, stillAllowed: { [weak self, weak column] in
            guard let self, let column else { return false }
            let snapshot = ProcessSnapshot()
            let moment = Self.handoffMoment(of: column, snapshot: snapshot)
            guard moment != .gone, !column.isRestartingShell else { return true }
            return column.pty?.agentChangedConversation(since: since, snapshot: snapshot) == false && (byUser ? moment.allowsUser : moment == .atRest(interrupted: true))
                && handoff.refusal(standings: planStandings, now: Date().timeIntervalSince1970) == nil
        }) { [weak self, weak task, weak column] message, failed in
            guard let self, let task else { return }
            if failed, let column {
                let snapshot = ProcessSnapshot()
                switch Self.handoffMoment(of: column, snapshot: snapshot) {
                case .gone:
                    quotaHandoffs[task.id] = .failed(handoff, column: column.id)
                case .draft, .busy where column.pty?.agentChangedConversation(since: since, snapshot: snapshot) == false:
                    // Typed or sent meanwhile, so nothing was stopped: the switch waits for it.
                    if byUser { quotaHandoffs[task.id] = .queued(handoff, column: column.id, since: since) }
                    else { quotaHandoffLog.giveBack(handoff, taskID: task.id) }
                    return updateSidebar()
                default: break
                }
            } else if !failed {
                quotaHandoffs[task.id] = nil
                if byUser { handoffChoices[task.profileID] = handoff }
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
        case .atRest, .background, .asked: true
        case .busy, .draft, .gone: false
        }
    }
}
