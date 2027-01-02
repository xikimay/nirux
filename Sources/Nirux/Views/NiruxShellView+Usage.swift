import AppKit

// MARK: - Token usage

extension NiruxShellView {
    /// Starts reading what the agents spend; `onReport` follows each read.
    func startUsageMonitor(onReport: @escaping (UsageReport) -> Void) {
        let monitor = UsageMonitor(
            sources: UsageSources(niruxOneShots: ClaudeOneShotRunner.usageFolder),
            catalog: { [weak self] in self?.usageCatalog() ?? UsageCatalog() }
        )
        refreshTaskBudgets()
        monitor.onReport = { [weak self] report in
            self?.refreshTaskBudgets()
            if let self, usageWindow?.window?.isVisible == true { updateUsageWindow() }
            self?.startColdLeadsAfresh(now: report.generatedAt)
            onReport(report)
        }
        usageMonitor = monitor
        monitor.start()
    }

    /// Each space's task budget, and whether it continues at a plan limit,
    /// read as each usage report lands: the sidebar asks several times a
    /// second, and the settings are on disk.
    func refreshTaskBudgets() {
        let defaults = workspaceStore.profiles.map { ($0.id, SpaceDefaultsStore.defaults(forSpace: $0.id)) }
        taskBudgets = Dictionary(defaults.compactMap { id, defaults in defaults.weeklyTaskBudget.map { (id, $0) } }) { first, _ in first }
        quotaPolicies = Dictionary(defaults.map { ($0.0, $0.1.quotaContinuityPolicy) }) { first, _ in first }
        handoffSpaces = Set(quotaPolicies.filter { $0.value.mode == .automatic }.keys)
        for record in transfers.records.values where record.automatic && !record.revoked {
            let policy = quotaPolicies[record.source.space] ?? .legacy(continueAtPlanLimit: false)
            let stillAllowed = policy.mode == .automatic
                && policy.isRoleAuthorized(record.role)
                && record.handoff.to.quotaProvider.map { target in
                    policy.destinations.contains { $0.provider == target && $0.model == record.handoff.targetModel }
                } ?? false
            if !stillAllowed, record.phase == .launching || record.phase == .uncertain {
                _ = transfers.change(record, to: .uncertain) { $0.revoked = true }
            }
        }
        updateSidebar()
    }

    /// Its row's usage; a task's has its space's budget, unless the user let
    /// it pass for now (`budgetPassedAt`); a Lead's or a plain workspace's none.
    func taskUsage(of workspace: WorkspaceState) -> SidebarTaskUsage? {
        usageMonitor?.report.flatMap { report in
            let spaceBudget = taskBudgets[workspace.profileID]
            let budget: Int? = if let spaceBudget,
                                  Self.isTask(workspace),
                                  !workspace.passesBudget(at: Date().timeIntervalSince1970) {
                spaceBudget
            } else {
                nil
            }
            var usage = SidebarTaskUsage(report, taskID: workspace.id, budget: budget)
            if workspace.isLead, report.week.total.weightedTokens > 0 {
                usage?.spaceWeekShare = (report.week.spaces[workspace.profileID]?.weightedTokens ?? 0) / report.week.total.weightedTokens
            }
            return usage
        }
    }

    /// Continue lifts the budget for this task for 7 days. Fresh start, only
    /// while its agents rest (it ends the worker's shell), resumes its worker
    /// with the same agent and model in a new conversation, and lifts it too.
    /// Close… asks as Close Workspace does.
    func takeBudgetChoice(_ choice: BudgetChoice, workspaceID: String) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }), Self.isTask(workspaces[index]) else { return }
        let task = workspaces[index]
        switch choice {
        case .keepGoing:
            passBudget(of: task)
        case .freshStart:
            guard sidebar.lastInfos.first(where: { $0.id == task.id })?.agentsRest == true else {
                return showToast("“\(task.title)” is working or asking: Fresh start waits until it rests.")
            }
            let snapshot = ProcessSnapshot()
            guard let worker = taskWorker(task, snapshot: snapshot), let agent = worker.runningOrDeferredAgent(snapshot: snapshot), agent.isLaunchable else {
                return showToast("Nirux couldn’t tell which agent this task runs.", tone: .error)
            }
            let model = worker.pty?.foregroundProcess(snapshot: snapshot).flatMap { AgentModels.launchModel(arguments: $0.arguments) }
            resumeTask(task, with: TaskAgentChoice(agent: agent, model: model), interactive: true, freshStart: true) { [weak self, weak task] message, failed in
                self?.showToast(message, tone: failed ? .error : .info)
                if !failed, let task { self?.passBudget(of: task) }
            }
        case .close:
            requestCloseWorkspace(at: index)
        }
    }

    private func passBudget(of task: WorkspaceState) {
        task.budgetPassedAt = Date().timeIntervalSince1970
        saveState()
        updateSidebar()
    }

    /// Past its space's budget over 7 days (`SidebarTaskUsage.isOverBudget`).
    func isOverBudget(_ workspace: WorkspaceState) -> Bool {
        taskUsage(of: workspace)?.isOverBudget ?? false
    }

    static let burnRows = 3
    static let burnActions = 3

    /// The tasks spending Claude's session now, most first: each one's share
    /// of the last `UsageReport.burnSpan`, its points of the 5-hour window when
    /// `readings` calibrate them, why, and what its row offers.
    func quotaBurnRows(readings: [QuotaReading]) -> [QuotaBurnRow] {
        guard let report = usageMonitor?.report else { return [] }
        let total = report.claudeBurn.values.reduce(0, +)
        guard total > 0 else { return [] }
        let pointsPerToken = QuotaCalibration.pointsPerToken(readings, minutes: report.claudeMinutes)
        let top = report.claudeBurn.sorted { $0.value > $1.value }.compactMap { id, tokens in
            workspaces.first { $0.id == id }.map { ($0, tokens) }
        }.prefix(Self.burnRows)
        let snapshot = ProcessSnapshot()
        return top.map { workspace, tokens in
            let queued = compactsAtTurnEnd.values.contains(workspace.id)
            let usage = taskUsage(of: workspace)
            return QuotaBurnRow(
                workspaceID: workspace.id, title: workspace.title, share: tokens / total, points: pointsPerToken.map { $0 * tokens }, tokens: tokens,
                cause: usage?.burnCause(compactsAtTurnEnd: queued),
                actions: burnActions(of: workspace, usage: usage, queued: queued, snapshot: snapshot)
            )
        }
    }

    /// Its row's own offers (Compact, Fresh start, its budget's choices), and
    /// "Compact at turn end" for a claude at work with a heavy context.
    private func burnActions(of workspace: WorkspaceState, usage: SidebarTaskUsage?, queued: Bool, snapshot: ProcessSnapshot) -> [QuotaBurnRow.Action] {
        let info = sidebar.lastInfos.first { $0.id == workspace.id }
        var actions: [QuotaBurnRow.Action] = handoffOffer(of: workspace, snapshot: snapshot).map { [.handoff($0)] } ?? []
        for (index, column) in workspace.columns.enumerated() {
            if let offer = info?.columns.first(where: { $0.index == index })?.contextOffer {
                actions += offer.choices.map { .contextOffer($0, column: column.id) }
            } else if !queued, !snapshot.isEmpty, usage?.isContextHeavy == true, claudeHoldings(workspace, column, snapshot)?.isBusy == true {
                actions.append(.compactAtTurnEnd(column: column.id))
            }
        }
        actions += (info?.budgetChoices ?? []).map { .budget($0) }
        // As many as a popover row holds.
        return Array(actions.prefix(Self.burnActions))
    }

    /// A quota alert's Compact at turn end, maybe hours later: queued only
    /// while its task still offers it, wherever it ranks now. False when
    /// it no longer applies.
    @discardableResult
    func takeNotifiedCompact(workspaceID: String, column: UUID) -> Bool {
        guard compactsAtTurnEnd[column] != workspaceID else { return true }
        let action = QuotaBurnRow.Action.compactAtTurnEnd(column: column)
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }),
              burnActions(of: workspace, usage: taskUsage(of: workspace), queued: compactsAtTurnEnd.values.contains(workspaceID), snapshot: ProcessSnapshot())
                .contains(action) else {
            showToast("Compact at turn end no longer applies there.")
            return false
        }
        takeBurnAction(action, workspaceID: workspaceID)
        return true
    }

    func takeBurnAction(_ action: QuotaBurnRow.Action, workspaceID: String) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        let workspace = workspaces[index]
        switch action {
        case .contextOffer(let choice, let columnID):
            guard let column = workspace.columns.firstIndex(where: { $0.id == columnID }) else { return }
            takeContextOffer(choice, workspaceIndex: index, columnIndex: column)
        case .budget(let choice):
            takeBudgetChoice(choice, workspaceID: workspaceID)
        case .handoff(let offer):
            takeQuotaHandoff(offer, of: workspace)
        case .compactAtTurnEnd(let columnID):
            guard workspace.columns.contains(where: { $0.id == columnID }) else { return }
            compactsAtTurnEnd[columnID] = workspaceID
            showToast("“\(workspace.title)” compacts when its turn ends.")
            updateSidebar()
        }
    }

    /// Each queued compaction whose claude rests types /compact once; one
    /// whose claude left is dropped, one with the user's draft in its prompt
    /// gives way and says so. A pass without the process table decides nothing.
    func runCompactsAtTurnEnd(snapshot: ProcessSnapshot) {
        guard !compactsAtTurnEnd.isEmpty, !snapshot.isEmpty else { return }
        for (columnID, workspaceID) in compactsAtTurnEnd {
            let workspace = workspaces.first { $0.id == workspaceID }
            let column = workspace?.columns.first { $0.id == columnID }
            let holdings = workspace.flatMap { workspace in column.flatMap { claudeHoldings(workspace, $0, snapshot) } }
            switch QueuedCompact.of(holdings) {
            case .wait:
                continue
            case .drop:
                compactsAtTurnEnd[columnID] = nil
            case .yield:
                compactsAtTurnEnd[columnID] = nil
                showToast("“\(workspace?.title ?? "")” won’t compact at turn end: its prompt holds a draft.")
            case .send:
                compactsAtTurnEnd[columnID] = nil
                // Compacted another way meanwhile (typed by hand, or by claude
                // itself): its context no longer weighs.
                guard let workspace, taskUsage(of: workspace)?.isContextHeavy == true else { continue }
                guard let uuid = column?.agentUUID, case .sent = sendTypedPrompt(agentUUID: uuid, prompt: "/compact") else {
                    showToast("Couldn’t type /compact: claude’s prompt isn’t free.", tone: .error)
                    continue
                }
            }
        }
    }

    /// The report and the limits now; Claude's weekly readings once read
    /// off the main thread: up to 8 days of them.
    func updateUsageWindow() {
        guard let usageWindow else { return }
        usageWindow.update(report: usageMonitor?.report, names: usageNames())
        updateUsageWindowLimits()
        guard let folder = usageWindowQuota?()?.readings else { return usageWindow.update(weekReadings: []) }
        let since = Date().timeIntervalSince1970 - Double(QuotaReadingLog.keptDays) * 86_400
        Task { [weak self, weak usageWindow] in
            let week = await Task.detached { QuotaReadingLog.read(in: folder, since: since)["seven_day"] ?? [] }.value
            guard self?.usageWindowQuota?()?.readings == folder else { return }
            usageWindow?.update(weekReadings: week)
        }
    }

    /// The limits alone, as the title bar's monitor judges them.
    func updateUsageWindowLimits() {
        usageWindow?.update(standings: usageWindowQuota?()?.standings ?? [])
    }

    func showUsageWindow() {
        let controller = usageWindow ?? UsageWindowController()
        usageWindow = controller
        updateUsageWindow()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// Nirux's spaces and tasks, for the ledger to credit each session: a
    /// session Nirux recorded goes to its task, another by its folder. A
    /// task's folder is the one Nirux made for it, else its repository's
    /// root (its worktree, the Lead's checkout); Leads come first, so a
    /// checkout's sessions go to its Lead.
    func usageCatalog() -> UsageCatalog {
        let profiles = workspaceStore.profiles
        let tasks = workspaces.sorted { $0.isLead && !$1.isLead }.compactMap { workspace in
            (workspace.taskFolder ?? workspace.gitContext?.identity.repositoryRoot).map {
                UsageCatalog.Task(id: workspace.id, spaceID: workspace.profileID, folder: $0)
            }
        }
        let recorded = profiles.flatMap { sessionLedger.sessions(inSpace: $0.id) }.compactMap { record in
            record.workspaceID.flatMap { workspaceID in
                UsageAgent(rawValue: record.agent.rawValue).map { (UsageSessionKey($0, record.sessionID), workspaceID) }
            }
        }
        return UsageCatalog(
            spaces: profiles.map { profile in
                UsageCatalog.Space(
                    id: profile.id,
                    repositories: profile.anchors.compactMap { anchor in
                        if case .gitRepository = anchor.kind { anchor.folder } else { nil }
                    },
                    folders: profile.anchors.compactMap { anchor in
                        if case .folder(let path) = anchor.kind { path } else { nil }
                    }
                )
            },
            tasks: tasks,
            sessionTasks: Dictionary(recorded) { first, _ in first }
        )
    }

    /// The offer under a Claude column at rest whose session is its task's
    /// latest (`ContextOffer`). Fresh start where it hands the work over:
    /// the Lead's terminal, a Nirux task's worker.
    func contextOffer(
        for column: ColumnState, in workspace: WorkspaceState, foreground: ForegroundProcess?, atRest: Bool,
        snapshot: ProcessSnapshot, now: TimeInterval
    ) -> ContextOffer? {
        ContextOffer(
            usageMonitor?.report?.latestSessions[workspace.id],
            ofSession: foreground.flatMap { $0.interactiveAgent == .claude ? column.claudeSessionID(of: $0) : nil },
            atRest: atRest,
            startsFresh: workspace.isLead
                ? column === workspace.leadTerminal
                : Self.isTask(workspace) && workspace.missionID != nil && taskWorker(workspace, snapshot: snapshot) === column,
            now: now
        )
    }

    /// A Claude Lead cold with a heavy context starts a new conversation
    /// where its space allows (`ColdLead`), handed its previous one: its
    /// next message would write the whole context again.
    func startColdLeadsAfresh(now: TimeInterval) {
        let snapshot = ProcessSnapshot()
        for lead in workspaces where lead.isLead && startsFresh(lead, snapshot: snapshot, now: now) {
            let context = usageMonitor?.report?.latestSessions[lead.id]?.contextTokens ?? 0
            leadHandover(lead) { [weak self] handover in
                // Read again: the user may have typed meanwhile.
                guard let self, self.startsFresh(lead, snapshot: ProcessSnapshot(), now: Date().timeIntervalSince1970) else { return }
                self.restartLead(lead, agent: .claude, handover: handover, focus: false) { [weak self] launched in
                    guard launched, let self else { return }
                    let space = self.profiles.first { $0.id == lead.profileID }?.name ?? lead.title
                    self.showToast("The Lead of “\(space)” started a new conversation: idle for an hour with \(UsageText.tokens(context)) of context.")
                }
            }
        }
    }

    private func startsFresh(_ lead: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval) -> Bool {
        guard !lead.isClosing, let column = lead.leadTerminal, !column.isRestartingShell, let pty = column.pty,
              let foreground = pty.foregroundProcess(snapshot: snapshot), foreground.interactiveAgent == .claude else { return false }
        return ColdLead.startsFresh(
            latest: usageMonitor?.report?.latestSessions[lead.id], sessionID: column.claudeSessionID(of: foreground),
            runningSince: foreground.instance.startedAt, now: now,
            spaceAllows: SpaceDefaultsStore.defaults(forSpace: lead.profileID).leadStartsFreshWhenCold,
            holdings: leadHoldings(lead, column: column, pty: pty, foreground: foreground, snapshot: snapshot)
        )
    }

    func leadHoldings(
        _ lead: WorkspaceState, column: ColumnState, pty: PtySession, foreground: ForegroundProcess, snapshot: ProcessSnapshot
    ) -> LeadHoldings {
        let status = column.liveAgent(snapshot: snapshot)?.status
        return LeadHoldings(
            isBusy: status != .idle,
            hasDialog: pty.pendingAgentDialog != nil || pty.agentVisibleDialog(foreground: foreground) != nil,
            hasQuestion: pty.agentQuestion(foreground: foreground) != nil
                || Self.sidebarTurnQuestion(of: column, status: status ?? .working, foreground: foreground) != nil,
            hasDraft: pty.hasPromptDraft,
            owesMissionReply: MissionStore.shared.missions.contains { $0.awaitsReply(from: lead.id) },
            runsItsQueue: mergeQueues.contains { key, queue in
                key.projectID == lead.profileID && queue.isRunning && queue.engine?.startedBy == .lead
            }
        )
    }

    /// What a fresh Lead is handed after its restart prompt: its previous
    /// conversation's last entry and where to read the rest. Read off the
    /// main thread.
    func leadHandover(_ lead: WorkspaceState, then done: @escaping @MainActor @Sendable ([String]) -> Void) {
        let previous = lead.leadAgentUUID.flatMap { previousSession(of: lead, agentUUID: $0) }
        let (id, spaceID) = (lead.id, lead.profileID)
        Self.offMain({ TaskResumeHandover.localContext(workspaceID: id, spaceID: spaceID, previous: previous) }) { context in
            done(Self.leadHandoverLines(previous: previous, context: context))
        }
    }

    nonisolated static func leadHandoverLines(previous: AgentSessionRecord?, context: [String]) -> [String] {
        guard let previous else { return context }
        return context + [
            "Previous conversation in Session History: \(previous.agent.rawValue) \(previous.sessionID). "
                + "Before acting, look there (history_search) for open threads, promises and decisions."
        ]
    }

    /// Compact types /compact as the user would, never after a draft. Fresh
    /// start asks to restart the Lead, or resumes a task's worker on Claude,
    /// on its model, in a new conversation with a handover.
    func takeContextOffer(_ choice: ContextOffer.Choice, workspaceIndex: Int, columnIndex: Int) {
        guard let workspace = workspaces[safe: workspaceIndex], let column = workspace.columns[safe: columnIndex],
              let uuid = column.agentUUID, let pty = column.pty else { return }
        // The user's own choice replaces a queued "Compact at turn end",
        // whether or not it goes through.
        compactsAtTurnEnd[column.id] = nil
        let foreground = pty.foregroundProcess(snapshot: ProcessSnapshot())
        let action = ContextOfferAction.of(
            choice, hasDraft: pty.hasPromptDraft, isLead: workspace.isLead,
            workerModel: foreground.flatMap { AgentModels.launchModel(arguments: $0.arguments) }
        )
        switch action {
        case .refuse(let message):
            showToast(message, tone: .error)
        case .typeCompact:
            guard case .sent = sendTypedPrompt(agentUUID: uuid, prompt: "/compact") else {
                return showToast("Couldn’t type /compact: claude’s prompt isn’t free.", tone: .error)
            }
        case .confirmLeadRestart:
            let spaceID = workspace.profileID
            leadHandover(workspace) { [weak self] handover in
                self?.requestRestartLead(spaceID: spaceID, handover: handover)
            }
        case .resumeTask(let model):
            resumeTask(workspace, with: TaskAgentChoice(agent: .claude, model: model), interactive: true, freshStart: true) { [weak self] message, failed in
                self?.showToast(message, tone: failed ? .error : .info)
            }
        }
    }

    func usageNames() -> UsageNames {
        UsageNames(
            tasks: Dictionary(workspaces.map { ($0.id, UsageNames.Task(title: $0.title, isLead: $0.isLead)) }) { first, _ in first },
            spaces: Dictionary(workspaceStore.profiles.map { ($0.id, $0.name) }) { first, _ in first }
        )
    }
}
