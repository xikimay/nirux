import AppKit

// MARK: - Going on with the other agent at a plan limit

extension NiruxShellView {
    var planStandings: [PlanStanding] { usageWindowQuota?()?.standings ?? [] }

    /// The terminal a handoff restarts: the Lead's, or a task's worker's on
    /// this Mac.
    private func handoffColumn(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> ColumnState? {
        guard !snapshot.isEmpty, !workspace.isResident, workspace.squad == nil, !workspace.isClosing, !workspace.isInactive, !workspace.isStarting,
              !workerIsReserved(workspace.id), !cloudHolds(workspace), workspace.isLead || Self.isTask(workspace) else { return nil }
        return workspace.isLead ? workspace.leadTerminal : taskWorker(workspace, snapshot: snapshot)
    }

    /// What a handoff would do there, and whether it may now.
    func quotaHandoff(
        of workspace: WorkspaceState, snapshot: ProcessSnapshot
    ) -> (handoff: QuotaHandoff, column: ColumnState, moment: QuotaHandoffMoment)? {
        guard let column = handoffColumn(of: workspace, snapshot: snapshot) else { return nil }
        let moment = Self.handoffMoment(of: column, snapshot: snapshot)
        let handoff: QuotaHandoff?
        switch (moment, quotaHandoffs[workspace.id]) {
        // Nothing runs there any more: the way on stays, whatever the limits say now.
        case (.gone, .failed(let failed, _)?): handoff = QuotaHandoff(from: failed.from, standings: planStandings) ?? failed
        case (.gone, _): handoff = nil
        default: handoff = column.pty?.runningAgent(snapshot: snapshot).flatMap { QuotaHandoff(from: $0, standings: planStandings) }
        }
        return handoff.map { ($0, column, moment) }
    }

    /// Whether `column`'s agent can be replaced now, as its hooks (Claude)
    /// or its own status (Codex) say. One that says nothing is busy.
    static func handoffMoment(of column: ColumnState, snapshot: ProcessSnapshot) -> QuotaHandoffMoment {
        guard !column.isRestartingShell, let pty = column.pty else { return .busy }
        guard !pty.hasExited else { return .gone }
        guard !snapshot.isEmpty else { return .busy }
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
        if let record = transfers.records[workspace.id], record.phase.holdsMail {
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: record.handoff, step: .details, detail: record.detail)
        }
        if case .queued(let handoff, let source)? = quotaHandoffs[workspace.id] {
            let column = workspace.columns.first { $0.id == source.column }
            let hasDraft = column.map { Self.handoffMoment(of: $0, snapshot: snapshot) } == .draft
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: hasDraft ? .queuedOnDraft : .queued)
        }
        guard quotaHandoffs[workspace.id] != nil || planStandings.contains(where: \.isInTrouble),
              let (handoff, column, moment) = quotaHandoff(of: workspace, snapshot: snapshot)
        else { return nil }
        if !workspace.isLead, moment != .gone, moment != .draft, moment != .busy,
           let hold = moment == .asked ? QuotaDecision.question : transferHold(workspace, column: column, snapshot: snapshot) {
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: .details, detail: hold.reason)
        }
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
        guard isActive || transfers.holds(workspace.id) || quotaHandoffs[workspace.id] != nil || workspace.columns.contains(where: { $0.pty?.agentTurnFailure?.isRateLimit == true })
        else { return nil }
        return handoffOffer(of: workspace, snapshot: snapshot)
    }

    /// Does what the button showed: goes on with the other agent now, at the
    /// turn's end while it works, once its draft is sent, or no longer.
    /// Nothing once the task moved on.
    func takeQuotaHandoff(_ pressed: SidebarHandoffOffer, of workspace: WorkspaceState) {
        defer { updateSidebar() }
        if pressed.step == .details { return showQuotaDetails(workspace) }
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
        let source = QuotaHandoffSource(
            column: column.id, process: column.pty?.foregroundProcess(snapshot: snapshot).flatMap { $0.interactiveAgent == nil ? nil : $0.instance },
            space: workspace.profileID, since: Date().timeIntervalSince1970
        )
        guard moment == .gone || source.process != nil else {
            return showToast("“\(workspace.title)” runs another program in front. Try again once it closes.")
        }
        switch moment {
        case .draft where workspace.isLead:
            showToast("The Lead has an unsent draft. Send it, then continue with \(name).", tone: .error)
        case .busy where workspace.isLead:
            showToast("The Lead is working. Continue with \(name) once its turn ends.")
        case .busy, .draft:
            compactsAtTurnEnd[column.id] = nil
            quotaHandoffs[workspace.id] = .queued(handoff, source)
        case _ where workspace.isLead:
            leadHandover(workspace) { [weak self, weak column] handover in
                self?.requestRestartLead(spaceID: workspace.profileID, agent: handoff.to, handover: handover) {
                    column.map { Self.handoffMoment(of: $0, snapshot: ProcessSnapshot()).allowsUser } ?? false
                }
            }
        case .gone where !QuotaHandoff.isOpen(handoff.to, standings: planStandings):
            showToast("\(name) is at its limit too. Resume with… in the task’s menu can start another agent.", tone: .error)
        case .atRest, .background, .asked, .gone:
            startHandoff(handoff, of: workspace, column: column, moment: moment, source: source, byUser: true)
        }
    }

    /// Each queued handoff whose agent rests starts once; then the tasks a
    /// full limit cut short go on by themselves where their space says so.
    /// A pass without the process table decides nothing.
    func runQuotaHandoffs(snapshot: ProcessSnapshot, now: TimeInterval) {
        guard !snapshot.isEmpty else { return }
        for record in transfers.records.values where record.phase == .stopping {
            reconcileStop(record, snapshot: snapshot)
        }
        // Starting one may run a pass that settles the next ones.
        for (taskID, progress) in quotaHandoffs where quotaHandoffs[taskID] == progress && !workerIsReserved(taskID) {
            guard let task = workspaces.first(where: { $0.id == taskID }) else {
                quotaHandoffs[taskID] = nil
                continue
            }
            switch progress {
            case .failed:
                // An agent runs there again.
                if quotaHandoff(of: task, snapshot: snapshot)?.moment != .gone { quotaHandoffs[taskID] = nil }
            case .queued(let handoff, let source):
                runQueued(handoff, of: task, source: source, snapshot: snapshot, now: now)
            }
        }
        guard !handoffSpaces.isEmpty, planStandings.contains(where: \.isInTrouble) else { return }
        for task in workspaces where handoffSpaces.contains(task.profileID) && !task.isLead && !task.usesChrome && quotaHandoffs[task.id] == nil {
            guard let (handoff, column, moment) = quotaHandoff(of: task, snapshot: snapshot) else { continue }
            preparePreview(of: task)
            guard handoff.isCertain, moment == .atRest(interrupted: true),
                  let front = column.pty?.foregroundProcess(snapshot: snapshot),
                  decision(handoff, task: task, column: column, moment: moment, snapshot: snapshot, now: now) == .start,
                  hooksReadBeforeTyping(), MissionEventCenter.shared.drain() else { continue }
            let source = QuotaHandoffSource(column: column.id, process: front.instance, space: task.profileID, since: now,
                                             failedAt: judgedTurnFailures[task.id]?.failedAt, session: sourceSession(column, front: front))
            guard stillStands(handoff, of: task, in: column, source: source) else { continue }
            judgedTurnFailures[task.id]?.finding = .settled
            guard quotaHandoffLog.take(handoff, taskID: task.id, now: now) else { continue }
            startHandoff(handoff, of: task, column: column, moment: moment, source: source, byUser: false)
        }
    }

    func sourceSession(_ column: ColumnState, front: ForegroundProcess) -> String? {
        front.interactiveAgent == .claude ? column.claudeSessionID(of: front) ?? column.pty?.agentTurnFailure?.sessionID
            : column.provenCodexSessionID(of: front)
    }

    func decision(
        _ handoff: QuotaHandoff, task: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment,
        snapshot: ProcessSnapshot, now: TimeInterval
    ) -> QuotaDecision {
        let automatic = handoffSpaces.contains(task.profileID)
        let cut = moment == .atRest(interrupted: true) && handoff.isCertain
            ? planLimitCut(of: task, in: column, handoff: handoff, snapshot: snapshot, now: now) : nil
        let hadRoom = planStandings.first { $0.agent == handoff.from }?.hadRoomAt
        var hold = transferHold(task, column: column, snapshot: snapshot)
        if let failure = judgedTurnFailures[task.id], let front = column.pty?.foregroundProcess(snapshot: snapshot),
           front.instance == failure.process, column.pty?.turnFailedAt(of: front) == failure.failedAt, failure.finding == .access { hold = .access }
        return QuotaDecision.decide(handoff: handoff, moment: moment, automated: automatic, cut: cut, hadRoom: hadRoom, hold: hold, now: now)
    }

    /// When the plan's limit cut the turn `task`'s agent just failed, unless
    /// this window had its switch: read once per failure.
    private func planLimitCut(
        of task: WorkspaceState, in column: ColumnState, handoff: QuotaHandoff, snapshot: ProcessSnapshot, now: TimeInterval
    ) -> TimeInterval? {
        guard let pty = column.pty, let foreground = pty.foregroundProcess(snapshot: snapshot), let failedAt = pty.turnFailedAt(of: foreground)
        else { return nil }
        var judged = JudgedTurnFailure(process: foreground.instance, failedAt: failedAt, finding: .unrecorded(since: now))
        if let last = judgedTurnFailures[task.id], last.process == judged.process, last.failedAt == failedAt { judged = last }
        switch judged.finding {
        case .cut(let at): return at
        case .settled, .unverifiedCall, .access: return nil
        case .unrecorded(let since):
            if quotaHandoffLog.hasMade(handoff, taskID: task.id) {
                judged.finding = .settled
            } else {
                switch pty.turnFailureCause(of: foreground, snapshot: snapshot) {
                case .usageLimit(let at): judged.finding = .cut(at: at)
                case .unverifiedCall: judged.finding = .unverifiedCall
                case .other: judged.finding = .settled
                case .unrecorded: if now - since > JudgedTurnFailure.recordGrace { judged.finding = .settled }
                }
            }
        }
        judgedTurnFailures = judgedTurnFailures.filter { id, _ in workspaces.contains { $0.id == id } }
        judgedTurnFailures[task.id] = judged
        return if case .cut(let at) = judged.finding { at } else { nil }
    }

    /// Why `task` is no longer what `source` was chosen for, if anything.
    private func change(since source: QuotaHandoffSource, of task: WorkspaceState, in column: ColumnState?, snapshot: ProcessSnapshot) -> String? {
        guard task.profileID == source.space else { return "it moved to another space" }
        let changed = column?.pty?.agentChangedConversation(of: source.process, since: source.since, snapshot: snapshot) == true
        return changed ? "its conversation changed" : nil
    }

    /// Checked again before anything stops, then before the other agent
    /// starts. One no one pressed needs its space's consent and fresh proof.
    private func stillStands(
        _ handoff: QuotaHandoff, of task: WorkspaceState, in column: ColumnState, source: QuotaHandoffSource,
        chosenAt: QuotaHandoffMoment? = nil
    ) -> Bool {
        let (snapshot, now) = (ProcessSnapshot(), Date().timeIntervalSince1970)
        let isAllowed = if chosenAt == nil {
            SpaceDefaultsStore.defaults(forSpace: source.space).continuesAtPlanLimit && handoff.isStillCertain(standings: planStandings, now: now)
        } else if source.process == nil {
            QuotaHandoff.isOpen(handoff.to, standings: planStandings)
        } else {
            handoff.refusal(standings: planStandings, now: now) == nil
        }
        guard isAllowed, !snapshot.isEmpty, !task.isResident, task.squad == nil, !cloudHolds(task),
              transferHold(task, column: column, snapshot: snapshot) == nil,
              change(since: source, of: task, in: column, snapshot: snapshot) == nil else { return false }
        let moment = Self.handoffMoment(of: column, snapshot: snapshot)
        // Stopped for this switch, words typed as it ended stay on screen.
        if moment == .gone { return source.process == nil || column.pty?.leftDraft == false }
        guard let front = column.pty?.foregroundProcess(snapshot: snapshot), front.instance == source.process,
              source.session == nil || sourceSession(column, front: front) == source.session else { return false }
        if let chosenAt { return moment == chosenAt && source.failedAt == column.pty?.turnFailedAt(of: front) }
        return moment == .atRest(interrupted: true) && source.failedAt == column.pty?.turnFailedAt(of: front)
    }

    private func runQueued(
        _ handoff: QuotaHandoff, of task: WorkspaceState, source: QuotaHandoffSource, snapshot: ProcessSnapshot, now: TimeInterval
    ) {
        let column = handoffColumn(of: task, snapshot: snapshot).flatMap { $0.id == source.column ? $0 : nil }
        // Another switch may have put another agent there meanwhile.
        let runsIt = column?.pty?.runningAgent(snapshot: snapshot) == handoff.from
        let moment = runsIt ? column.map { Self.handoffMoment(of: $0, snapshot: snapshot) } ?? .gone : .gone
        let yield = { [self] (reason: String) in
            quotaHandoffs[task.id] = nil
            showToast("“\(task.title)” didn’t switch to \(QuotaHandoff.name(handoff.to)): \(reason).")
        }
        if let change = change(since: source, of: task, in: runsIt ? column : nil, snapshot: snapshot) { return yield(change) }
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
                quotaHandoffs[task.id] = .queued(handoff, source)
                return
            }
            if let column { startHandoff(handoff, of: task, column: column, moment: moment, source: source, byUser: true) }
        }
    }

    func startHandoff(
        _ handoff: QuotaHandoff, of task: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment,
        source: QuotaHandoffSource, byUser: Bool, approved: QuotaTransfer? = nil
    ) {
        compactsAtTurnEnd[column.id] = nil
        let (from, to) = (QuotaHandoff.name(handoff.from), QuotaHandoff.name(handoff.to))
        let snapshot = ProcessSnapshot()
        guard let worker = column.agentUUID else { return }
        if moment == .asked { return showToast(QuotaDecision.question.reason) }
        if byUser, moment == .atRest(interrupted: true), let pty = column.pty,
           let front = pty.foregroundProcess(snapshot: snapshot), pty.turnFailureCause(of: front, snapshot: snapshot) == .unverifiedCall {
            return showToast(QuotaDecision.effect.reason, tone: .error)
        }
        if let hold = transferHold(task, column: column, snapshot: snapshot) {
            return showToast(hold.reason, tone: .error)
        }
        var origin = source
        if let front = column.pty?.foregroundProcess(snapshot: snapshot) {
            origin.session = sourceSession(column, front: front)
            origin.failedAt = column.pty?.turnFailedAt(of: front)
        }
        let transfer = approved ?? QuotaTransfer(id: UUID(), task: task.id, worker: worker, mission: task.missionID, source: origin,
                                     handoff: handoff, automatic: !byUser, started: Date().timeIntervalSince1970)
        resumeTask(task, with: TaskAgentChoice(agent: handoff.to, model: nil), transfer: transfer, stillAllowed: { [weak self, weak task, weak column] in
            guard let self, let task, let column else { return false }
            return transferIsCurrent(transfer, task: task, column: column)
                && stillStands(handoff, of: task, in: column, source: transfer.source, chosenAt: byUser ? moment : nil)
        }) { [weak self, weak task, weak column] message, failed in
            guard let self, let task else { return }
            if failed, let column {
                if message == QuotaDecision.access.reason { judgedTurnFailures[task.id]?.finding = .access }
                if let saved = transfers.records[task.id], saved.id == transfer.id {
                    if saved.phase == .stopping {
                        _ = transfers.change(saved, to: .stopped)
                    } else if saved.phase.holdsMail {
                        if saved.phase == .launching { _ = transfers.change(saved, to: .uncertain) }
                        showToast(message, tone: .error)
                        return updateSidebar()
                    }
                }
                let snapshot = ProcessSnapshot()
                let moment = Self.handoffMoment(of: column, snapshot: snapshot)
                if moment == .gone {
                    quotaHandoffs[task.id] = .failed(handoff, column: column.id)
                } else if !byUser, !stillStands(handoff, of: task, in: column, source: source) {
                    // Called off before anything stopped, it may come back.
                    quotaHandoffLog.giveBack(handoff, taskID: task.id)
                    judgedTurnFailures[task.id] = nil
                    return updateSidebar()
                } else if byUser, approved == nil, [.draft, .busy].contains(moment), change(since: source, of: task, in: column, snapshot: snapshot) == nil {
                    // Typed or sent meanwhile: the switch waits for it.
                    quotaHandoffs[task.id] = .queued(handoff, source)
                    return updateSidebar()
                }
            } else if !failed {
                quotaHandoffs[task.id] = nil
            }
            let back = handoff.resetsAt.map { " \(from) is back " + ClaudeUsageLimits.atClockText($0, now: Date().timeIntervalSince1970, calendar: .current) + "." }
            showToast(failed ? message : "“\(task.title)” continues with \(to) in a new conversation.\(back ?? "")", tone: failed ? .error : .info)
            updateSidebar()
        }
    }

    /// What `defaults`' agent gives way to for a new task: the other one while
    /// its limit is full, where the space continues by itself. A switch the
    /// user made is its task's alone.
    func agentForNewTasks(_ defaults: SpaceDefaults) -> CodingAgent {
        guard defaults.continuesAtPlanLimit, QuotaAccess.allows(defaults.shellEnvironment), let handoff = QuotaHandoff(from: defaults.taskAgent, standings: planStandings), handoff.isCertain
        else { return defaults.taskAgent }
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
