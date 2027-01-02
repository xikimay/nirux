import AppKit
import NiruxCore

// MARK: - Going on with the other agent at a plan limit

extension NiruxShellView {
    var planStandings: [PlanStanding] { usageWindowQuota?()?.standings ?? [] }

    func quotaPolicy(forSpace spaceID: String) -> QuotaContinuityPolicy {
        quotaPolicies[spaceID] ?? SpaceDefaultsStore.defaults(forSpace: spaceID).quotaContinuityPolicy
    }

    func quotaRole(of workspace: WorkspaceState) -> QuotaContinuityRole {
        if cloudHolds(workspace) { return .cloud }
        if workspace.isLead { return .lead }
        if workspace.isResident {
            let inSquad = workspaces.contains { owner in
                owner.squad?.present.contains { $0.kept?.workspaceID == workspace.id } == true
            }
            return inSquad ? .keptSquad : .kept
        }
        if workspace.squad != nil { return .squad }
        return .local
    }

    /// Providers already tried in the active incident chain for `task` (always includes `source`), preventing loops.
    func attemptedProviders(of task: WorkspaceState, worker: String? = nil, source: CodingAgent, now: TimeInterval) -> [QuotaProvider] {
        var list: [QuotaProvider] = []
        func append(_ agent: CodingAgent) {
            guard let provider = agent.quotaProvider, !list.contains(provider) else { return }
            list.append(provider)
        }
        if let wait = transfers.wait(forTask: task.id, worker: worker) {
            for agent in wait.attempted { append(agent) }
        }
        if let record = transfers.record(forTask: task.id, worker: worker) {
            let stillSameIncident = record.phase != .released
                && (record.handoff.resetsAt.map { $0 > now } ?? (now - record.started < 5 * 3600))
            if stillSameIncident {
                for agent in record.attempted { append(agent) }
                if record.phase == .committed || record.phase == .stopped {
                    append(record.handoff.to)
                }
            }
        }
        append(source)
        return list
    }

    /// Eligible worker terminals of `workspace` with their role.
    /// Cloud-owned workspaces return none (exclusive cloud ownership).
    func quotaTargets(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> [(column: ColumnState, role: QuotaContinuityRole)] {
        guard !snapshot.isEmpty, !workspace.isClosing, !workspace.isInactive, !workspace.isStarting,
              !workspace.startedOutsideNirux, !workspace.usesChrome, !cloudHolds(workspace) else { return [] }
        if workspace.isLead {
            guard let column = workspace.leadTerminal, !column.isClosing else { return [] }
            return [(column, .lead)]
        }
        if workspace.isResident {
            guard let column = taskWorker(workspace, snapshot: snapshot), !column.isClosing else { return [] }
            return [(column, quotaRole(of: workspace))]
        }
        if let squad = workspace.squad, !workspace.isThreadOnly {
            return squad.present.compactMap { member in
                guard let column = workspace.columns.first(where: { $0.agentUUID == member.agentUUID && !$0.isClosing }) else { return nil }
                return (column, .squad)
            }
        }
        guard Self.isTask(workspace), let column = taskWorker(workspace, snapshot: snapshot), !column.isClosing else { return [] }
        return [(column, .local)]
    }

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
        let now = Date().timeIntervalSince1970
        let policy = quotaPolicy(forSpace: workspace.profileID)
        let handoff: QuotaHandoff?
        switch (moment, quotaHandoffs[workspace.id]) {
        // Nothing runs there any more: the way on stays, whatever the limits say now.
        case (.gone, .failed(let failed, _)?):
            let dest = failed.to.quotaProvider.map {
                QuotaContinuityDestination(provider: $0, model: failed.targetModel, modelGroup: failed.targetModelGroup)
            }
            handoff = dest.flatMap { QuotaHandoff(from: failed.from, to: $0, standings: planStandings, now: now) } ?? failed
        case (.gone, _):
            handoff = nil
        default:
            handoff = column.pty?.runningAgent(snapshot: snapshot).flatMap { agent in
                bestHandoff(from: agent, in: workspace, column: column, moment: moment, policy: policy, snapshot: snapshot, now: now)
            }
        }
        return handoff.map { ($0, column, moment) }
    }

    private func bestHandoff(
        from agent: CodingAgent, in workspace: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment,
        policy: QuotaContinuityPolicy, snapshot: ProcessSnapshot, now: TimeInterval
    ) -> QuotaHandoff? {
        let attempted = Set(attemptedProviders(of: workspace, source: agent, now: now))
        let destinations = policy.destinations.filter { CodingAgent($0.provider) != agent && !attempted.contains($0.provider) }
        let env = SpaceDefaultsStore.defaults(forSpace: workspace.profileID).shellEnvironment
        // Prefer the first ready destination in configured order, else the first open manual offer.
        var fallback: QuotaHandoff?
        for destination in destinations {
            if let offer = QuotaHandoff(from: agent, to: destination, standings: planStandings, now: now) {
                let status = QuotaHandoff.candidateStatus(
                    for: destination, standings: planStandings, environment: env, activeDestinations: [], now: now
                ).status
                if status == .ready { return offer }
                if fallback == nil { fallback = offer }
            }
        }
        if let fallback { return fallback }
        // Discordant model refusal (e.g. Opus refused while aggregate account gauge isn't out)
        // or Antigravity out: surface a manual choice without inventing a gauge.
        let isDiscordantRefusal = agent == .claude && moment == .atRest(interrupted: true) && refusesModelAlone(workspace, in: column, snapshot: snapshot)
        let isAgyOut = agent == .agy && planStandings.first(where: { $0.agent == .agy })?.outlook == .out
        if isDiscordantRefusal || isAgyOut {
            for destination in destinations {
                if let offer = QuotaHandoff.manualOffer(from: agent, to: destination, standings: planStandings, now: now) {
                    return offer
                }
            }
        }
        return nil
    }

    /// Whether `column`'s agent can be replaced now, as its hooks (Claude)
    /// or its own status (Codex / Antigravity) say. One that says nothing is busy.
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
        case .agy:
            if let turn = pty.agyTurn, turn.process == foreground.instance {
                guard let ended = turn.ended else { return .busy }
                interrupted = ended == .error
            } else {
                switch pty.programStatus(of: foreground)?.state {
                case .working?, .blocked?, nil: return .busy
                case .error?: interrupted = true
                case .idle?, .done?: interrupted = false
                }
            }
        default:
            return .busy
        }
        return pty.hasPromptDraft ? .draft : .atRest(interrupted: interrupted)
    }

    /// A Squad has several seats: whose words these are.
    static func naming(_ worker: String, in workspace: WorkspaceState, _ words: String) -> String {
        [workspace.squad?.member(worker)?.name, words].compactMap { $0 }.joined(separator: ": ")
    }

    func handoffOffer(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> SidebarHandoffOffer? {
        if let record = transfers.holding(workspace.id) {
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: record.handoff, step: .details,
                                       detail: Self.naming(record.worker, in: workspace, record.detail))
        }
        if case .queued(let handoff, let source)? = quotaHandoffs[workspace.id] {
            let column = workspace.columns.first { $0.id == source.column }
            let hasDraft = column.map { Self.handoffMoment(of: $0, snapshot: snapshot) } == .draft
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: hasDraft ? .queuedOnDraft : .queued)
        }
        if let wait = transfers.wait(forTask: workspace.id) {
            let target = quotaPolicy(forSpace: workspace.profileID).destinations.first { CodingAgent($0.provider) != wait.source }
                ?? QuotaContinuityDestination(provider: wait.source == .claude ? .codex : .claude)
            let placeholder = QuotaHandoff(
                from: wait.source, to: CodingAgent(target.provider), stopsAt: nil, resetsAt: wait.nextCheckAt,
                sourceIsUnread: false, targetIsUnread: true, window: nil,
                targetModel: target.model, targetModelGroup: target.modelGroup
            )
            let clock = wait.nextCheckAt.map {
                "\(QuotaHandoff.name(wait.source)) is out · next check " + ClaudeUsageLimits.clockText($0, now: Date().timeIntervalSince1970, calendar: .current)
            }
            let detail = wait.needsRecheck ? "Waiting for a fresh reading" : (clock ?? wait.reason)
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: placeholder, step: .details, detail: detail)
        }
        let hasTrouble = planStandings.contains(where: \.isInTrouble)
            || workspace.columns.contains(where: { $0.pty?.agentTurnFailure?.reachedUsageLimit == true })
        guard quotaHandoffs[workspace.id] != nil || hasTrouble,
              let (handoff, column, moment) = quotaHandoff(of: workspace, snapshot: snapshot)
        else { return nil }
        if !workspace.isLead, moment != .gone, moment != .draft, moment != .busy,
           let hold = moment == .asked ? QuotaHold.question : transferHold(workspace, column: column, snapshot: snapshot) {
            return SidebarHandoffOffer(workspaceID: workspace.id, handoff: handoff, step: .details, detail: hold.description)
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
        guard isActive || transfers.holds(workspace.id) || transfers.wait(forTask: workspace.id) != nil
            || quotaHandoffs[workspace.id] != nil
            || workspace.columns.contains(where: { $0.pty?.agentTurnFailure?.isRateLimit == true })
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
        case .gone where handoff.to != .agy && !QuotaHandoff.isOpen(handoff.to, standings: planStandings):
            showToast("\(name) is at its limit too. Resume with… in the task’s menu can start another agent.", tone: .error)
        case .atRest, .background, .asked, .gone:
            startHandoff(handoff, of: workspace, column: column, moment: moment, source: source, byUser: true)
        }
    }

    /// Unified evaluation through `QuotaDecisionEngine` for UI, Lead diagnostics and runtime execution.
    func evaluateQuotaDecision(
        of task: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment,
        snapshot: ProcessSnapshot, now: TimeInterval, activeDestinations: Set<QuotaProvider>? = nil,
        role explicitRole: QuotaContinuityRole? = nil
    ) -> (result: QuotaDecisionEngine.Result, handoff: QuotaHandoff?, sourceAgent: CodingAgent, awaitsReading: Bool)? {
        guard let agent = column.pty?.runningAgent(snapshot: snapshot), let sourceProvider = agent.quotaProvider else { return nil }
        let policy = quotaPolicy(forSpace: task.profileID)
        let role = explicitRole ?? quotaRole(of: task)
        let worker = column.agentUUID
        let key = QuotaTransfer.journalKey(task: task.id, worker: worker ?? "", role: role)
        let env = SpaceDefaultsStore.defaults(forSpace: task.profileID).shellEnvironment
        let reservedProviders = activeDestinations ?? activeQuotaDestinations
        let attempted = attemptedProviders(of: task, worker: worker, source: agent, now: now)
        let front = column.pty?.foregroundProcess(snapshot: snapshot)

        // Check account scoping on Claude: a Claude on another account doesn't match the title bar's account gauge.
        let otherAccount = agent == .claude && column.isClaudeOnOtherAccount(foregroundProcess: front)

        let safety: QuotaDecisionEngine.Safety
        if moment == .draft { safety = .draft }
        else if moment == .asked { safety = .question }
        else if case .background = moment { safety = .unknown }
        else if let hold = transferHold(task, column: column, snapshot: snapshot) {
            switch hold {
            case .draft: safety = .draft
            case .question: safety = .question
            case .effect: safety = .effect
            case .delivery: safety = .delivery
            case .journal: safety = .ready
            default: safety = .busy
            }
        } else if moment == .busy { safety = .busy }
        else { safety = .ready }
        let failure = judgedFailure(key, in: column, snapshot: snapshot)
        let fullUntil = front.flatMap { front in
            transfers.waits[key]?.fullUntil(for: front.instance, failedAt: column.pty?.turnFailedAt(of: front), now: now)
        }

        let incident = classifyIncident(
            of: task, key: key, in: column, agent: agent, moment: moment, fullUntil: fullUntil, otherAccount: otherAccount,
            snapshot: snapshot, now: now
        )
        let candidates = policy.destinations.map { dest in
            var candidate = QuotaHandoff.candidateStatus(
                for: dest, standings: planStandings, environment: env, activeDestinations: reservedProviders, now: now
            )
            if otherAccount, dest.provider == .claude {
                candidate = .init(destination: dest, status: .permissions, detail: "worker uses another account")
            }
            if failure == .access, candidate.status == .ready {
                candidate = .init(destination: dest, status: .permissions, detail: QuotaHold.access.description)
            }
            return candidate
        }

        let input = QuotaDecisionEngine.Input(
            phase: .observed,
            incident: incident,
            role: role,
            roleAuthorized: policy.isRoleAuthorized(role),
            policy: policy.mode,
            source: sourceProvider,
            sameSource: true,
            pinned: task.quotaPreference == .pinned,
            safety: safety,
            journalWritable: !transfers.unreadable,
            alreadyReserved: workerIsReserved(task.id, worker: worker),
            prior: .running,
            targetExited: false,
            receipt: .none,
            selected: nil,
            candidates: candidates,
            attempted: attempted,
            isRelaunch: false,
            allowVerification: false
        )
        let result = QuotaDecisionEngine.decide(input)
        let handoff: QuotaHandoff?
        if case .start(let dest) = result.action {
            handoff = QuotaHandoff(from: agent, to: dest, standings: planStandings, now: now, fullUntil: fullUntil)
        } else {
            handoff = bestHandoff(from: agent, in: task, column: column, moment: moment, policy: policy, snapshot: snapshot, now: now)
        }
        let awaitsReading = candidates.contains { $0.status == .unknown && !attempted.contains($0.destination.provider) }
        return (result, handoff, agent, awaitsReading)
    }

    /// What Nirux read about the turn `column`'s agent last failed.
    func judgedFailure(_ key: String, in column: ColumnState, snapshot: ProcessSnapshot) -> JudgedTurnFailure.Finding? {
        guard let judged = judgedTurnFailures[key], let front = column.pty?.foregroundProcess(snapshot: snapshot),
              front.instance == judged.process, column.pty?.turnFailedAt(of: front) == judged.failedAt else { return nil }
        return judged.finding
    }

    /// Claude stopped on a usage limit that isn't its plan's: one model's.
    private func refusesModelAlone(_ task: WorkspaceState, in column: ColumnState, snapshot: ProcessSnapshot) -> Bool {
        guard let pty = column.pty, let front = pty.foregroundProcess(snapshot: snapshot),
              case .usageLimit = pty.turnFailureCause(of: front, snapshot: snapshot) else { return false }
        let key = QuotaTransfer.journalKey(task: task.id, worker: column.agentUUID ?? "", role: quotaRole(of: task))
        return switch judgedFailure(key, in: column, snapshot: snapshot) {
        case .cut?, .access?: false
        case .unverifiedCall?, .unrecorded?, .settled?, nil: true
        }
    }

    private func classifyIncident(
        of task: WorkspaceState, key: String, in column: ColumnState, agent: CodingAgent, moment: QuotaHandoffMoment,
        fullUntil: TimeInterval?, otherAccount: Bool, snapshot: ProcessSnapshot, now: TimeInterval
    ) -> QuotaDecisionEngine.Incident {
        if otherAccount { return .ambiguous }
        let standing = planStandings.first { $0.agent == agent }
        if agent == .agy {
            // Antigravity does not currently report structured turn-end quota failure causes.
            if standing?.outlook == .out { return .unsupported }
            return standing?.hasRoom == true ? .reset : .stale
        }
        if case .stops? = standing?.outlook {
            return standing?.leading?.stale == false ? .forecast : .stale
        }
        guard let standing, standing.outlook == .out else {
            // No invented gauge: an Opus refusal while the account has room asks.
            if agent == .claude, moment == .atRest(interrupted: true), refusesModelAlone(task, in: column, snapshot: snapshot) { return .ambiguous }
            if standing?.hasRoom == true { return .reset }
            // A window past its reset has no reading: a wait goes on until one comes.
            return transfers.waits[key] == nil ? .network : .stale
        }
        let isProven = fullUntil != nil
        guard moment == .atRest(interrupted: true), standing.resetsAt.map({ $0 <= now }) != true,
              isProven || standing.leading?.stale == false else { return .stale }
        guard let cut = planLimitCut(of: task, key: key, in: column, source: agent, standing: standing, snapshot: snapshot, now: now) else {
            return judgedFailure(key, in: column, snapshot: snapshot) == .settled ? .network : .stale
        }
        guard let hadRoom = standing.hadRoomAt, cut > hadRoom, cut <= now + 1, isProven || now - cut <= 15 * 60 else { return .stale }
        return .quota
    }

    /// Triggers recheck of durable waits (never assuming capacity until fresh readings land).
    func recheckWaitingQuotaHandoffs(now: TimeInterval = Date().timeIntervalSince1970) {
        let snapshot = ProcessSnapshot()
        for wait in transfers.waits.values {
            _ = transfers.markRecheckNeeded(for: wait.journalKey, at: now)
        }
        triggerQuotaRecheck?()
        runQuotaHandoffs(snapshot: snapshot, now: now)
        updateSidebar()
    }

    /// Each queued handoff whose agent rests starts once; then durable waits are
    /// rechecked when due; then tasks (and opted-in Lead, kept agents, Squad seats)
    /// cut short by a confirmed plan limit are arbitrated across spaces and
    /// destinations without stampedes or loops.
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

        // Handle durable waits whose reset time arrived: request a fresh reading instead of assuming capacity.
        var triggeredRecheck = false
        for wait in transfers.waits.values {
            guard let task = workspaces.first(where: { $0.id == wait.task && !$0.isClosing && !$0.isInactive }),
                  !cloudHolds(task), !workerIsReserved(task.id, worker: wait.worker) else {
                if !workspaces.contains(where: { $0.id == wait.task && !$0.isClosing && !$0.isInactive }) {
                    transfers.clearWait(for: wait.journalKey)
                }
                continue
            }
            if wait.isDue(at: now) {
                transfers.markRecheckNeeded(for: wait.journalKey, at: now)
                if !triggeredRecheck {
                    triggeredRecheck = true
                    triggerQuotaRecheck?()
                }
            }
            guard let column = task.columns.first(where: { $0.agentUUID == wait.worker && !$0.isClosing }) else { continue }
            let sourceHasRoom = planStandings.first { $0.agent == wait.source }?.hasRoom == true
            if wentOn(since: wait, in: column, snapshot: snapshot)
                || sourceHasRoom && column.runningOrDeferredAgent(snapshot: snapshot) == wait.source {
                transfers.clearWait(for: wait.journalKey)
            }
        }

        let hasAnyPolicy = quotaPolicies.values.contains { $0.mode != .off } || !handoffSpaces.isEmpty
        guard hasAnyPolicy, planStandings.contains(where: \.isInTrouble) || !transfers.waits.isEmpty else { return }

        struct ReadyCandidate {
            let entry: QuotaArbiter.Entry
            let key: String
            let task: WorkspaceState
            let column: ColumnState
            let role: QuotaContinuityRole
            let moment: QuotaHandoffMoment
            let handoff: QuotaHandoff
            let front: ForegroundProcess
            let skipped: [String]
            let attempted: [CodingAgent]
        }

        var readyToStart: [ReadyCandidate] = []
        let activeDestinations = activeQuotaDestinations

        for task in workspaces where quotaHandoffs[task.id] == nil {
            let policy = quotaPolicy(forSpace: task.profileID)
            for (column, role) in quotaTargets(of: task, snapshot: snapshot) {
                guard let worker = column.agentUUID else { continue }
                let key = QuotaTransfer.journalKey(task: task.id, worker: worker, role: role)
                guard !workerIsReserved(task.id, worker: worker) else { continue }
                guard policy.mode != .off else {
                    transfers.clearWait(for: key)
                    continue
                }
                let moment = Self.handoffMoment(of: column, snapshot: snapshot)
                guard let evaluated = evaluateQuotaDecision(
                    of: task, column: column, moment: moment, snapshot: snapshot, now: now, activeDestinations: [], role: role
                ) else { continue }

                // Local summary preparation on forecast or confirmed limit — zero paid turns.
                if evaluated.result.action == .prepare || evaluated.result.action.launchesAgent || transfers.waits[key] != nil {
                    preparePreview(of: task)
                }

                guard policy.mode == .automatic, policy.isRoleAuthorized(role), task.quotaPreference != .pinned else {
                    transfers.clearWait(for: key)
                    continue
                }

                let skipped = evaluated.result.skipped.map(\.line)
                switch evaluated.result.action {
                case .start(let dest):
                    guard let handoff = evaluated.handoff, handoff.isCertain, moment == .atRest(interrupted: true),
                          let front = column.pty?.foregroundProcess(snapshot: snapshot) else { continue }
                    let waitingSince = transfers.waits[key]?.waitingSince ?? judgedTurnFailures[key]?.failedAt ?? now
                    let attempted = attemptedProviders(of: task, worker: worker, source: evaluated.sourceAgent, now: now).map(CodingAgent.init)
                    readyToStart.append(ReadyCandidate(
                        entry: QuotaArbiter.Entry(taskID: key, spaceID: task.profileID, destination: dest.provider, waitingSince: waitingSince),
                        key: key, task: task, column: column, role: role, moment: moment, handoff: handoff, front: front, skipped: skipped, attempted: attempted
                    ))
                case .hold(let hold) where [.capacity, .queue, .access, .unsupported].contains(hold):
                    guard moment == .atRest(interrupted: true),
                          let front = column.pty?.foregroundProcess(snapshot: snapshot) else { continue }
                    let attempted = attemptedProviders(of: task, worker: worker, source: evaluated.sourceAgent, now: now).map(CodingAgent.init)
                    recordWait(
                        hold, of: task, column: column, worker: worker, role: role, front: front, source: evaluated.sourceAgent,
                        attempted: attempted, skipped: skipped, awaitsReading: evaluated.awaitsReading, now: now
                    )
                case .stay:
                    transfers.clearWait(for: key)
                default:
                    break
                }
            }
        }

        // Arbitrate ready tasks: at most one new reservation per free destination provider at a time,
        // prioritizing the foreground task, then fair round-robin across spaces, then oldest waiting.
        let activeKey: String? = activeWorkspace.flatMap { active in
            if active.squad != nil, !active.isThreadOnly, let focused = active.columns[safe: active.focusedIndex]?.agentUUID {
                return "\(active.id):\(focused)"
            }
            return active.id
        }
        let chosen = QuotaArbiter.selectNext(
            waiting: readyToStart.map(\.entry),
            activeDestinations: activeDestinations,
            activeTaskID: activeKey,
            lastServedSpace: transfers.lastServedSpace
        )
        let chosenKeys = Set(chosen.map(\.taskID))

        // Record durable queue wait for ready tasks that yielded to another task on the same destination.
        for candidate in readyToStart where !chosenKeys.contains(candidate.key) {
            guard let worker = candidate.column.agentUUID else { continue }
            recordWait(
                .queue, of: candidate.task, column: candidate.column, worker: worker, role: candidate.role, front: candidate.front,
                source: candidate.handoff.from, attempted: candidate.attempted, skipped: candidate.skipped, awaitsReading: false, now: now
            )
        }

        for picked in chosen {
            guard let candidate = readyToStart.first(where: { $0.key == picked.taskID }),
                  hooksReadBeforeTyping(), MissionEventCenter.shared.drain() else { continue }
            let source = QuotaHandoffSource(
                column: candidate.column.id, process: candidate.front.instance, space: candidate.task.profileID, since: now,
                failedAt: judgedTurnFailures[candidate.key]?.failedAt,
                session: sourceSession(candidate.column, front: candidate.front)
            )
            guard stillStands(candidate.handoff, of: candidate.task, in: candidate.column, source: source, role: candidate.role) else { continue }
            guard quotaHandoffLog.take(candidate.handoff, taskID: candidate.key, now: now) else { continue }
            judgedTurnFailures[candidate.key]?.finding = .settled
            startHandoff(
                candidate.handoff, of: candidate.task, column: candidate.column, moment: candidate.moment,
                source: source, byUser: false, attempted: candidate.attempted, skippedReasons: candidate.skipped, role: candidate.role
            )
        }
    }

    /// Its first reading, its attempts and since when it waits stay from one pass to the next.
    private func recordWait(
        _ hold: QuotaHold, of task: WorkspaceState, column: ColumnState, worker: String, role: QuotaContinuityRole, front: ForegroundProcess,
        source: CodingAgent, attempted: [CodingAgent], skipped: [String], awaitsReading: Bool, now: TimeInterval
    ) {
        let existing = transfers.waits[QuotaTransfer.journalKey(task: task.id, worker: worker, role: role)]
        transfers.recordWait(QuotaWait(
            id: existing?.id ?? UUID(), task: task.id, space: task.profileID, worker: worker,
            source: source, sourceProcess: front.instance, sourceSession: sourceSession(column, front: front),
            sourceFailedAt: column.pty?.turnFailedAt(of: front),
            sourceResetsAt: planStandings.first { $0.agent == source }?.resetsAt,
            attempted: attempted, waitingSince: existing?.waitingSince ?? now,
            nextCheckAt: QuotaHandoff.nextResetTime(
                source: source, destinations: quotaPolicy(forSpace: task.profileID).destinations, standings: planStandings, now: now
            ),
            lastCheckedAt: existing?.lastCheckedAt, needsRecheck: existing?.needsRecheck == true && awaitsReading,
            code: "hold:\(hold.rawValue)", reason: hold.description, skippedReasons: skipped, role: role
        ))
    }

    /// The user left nothing to hand over: the agent goes on, or another one took its place.
    private func wentOn(since wait: QuotaWait, in column: ColumnState, snapshot: ProcessSnapshot) -> Bool {
        guard let pty = column.pty, let front = pty.foregroundProcess(snapshot: snapshot), let agent = front.interactiveAgent else { return false }
        if agent != wait.source { return true }
        if front.instance == wait.sourceProcess { return pty.turnFailedAt(of: front) != wait.sourceFailedAt }
        return pty.startedTurn(since: wait.waitingSince, by: front.instance) || (pty.agentLastUserPromptAt ?? 0) > wait.waitingSince
    }

    func sourceSession(_ column: ColumnState, front: ForegroundProcess) -> String? {
        switch front.interactiveAgent {
        case .claude: column.claudeSessionID(of: front) ?? column.pty?.agentTurnFailure?.sessionID
        case .codex: column.provenCodexSessionID(of: front)
        case .agy: column.boundAgySessionID(of: front.instance) ?? AgyLaunch.resumedConversation(in: front.arguments)
        default: nil
        }
    }

    /// When the plan's limit cut the turn `task`'s agent just failed, unless
    /// this window had its switch: read once per failure.
    private func planLimitCut(
        of task: WorkspaceState, key: String, in column: ColumnState, source: CodingAgent, standing: PlanStanding,
        snapshot: ProcessSnapshot, now: TimeInterval
    ) -> TimeInterval? {
        guard let pty = column.pty, let foreground = pty.foregroundProcess(snapshot: snapshot), let failedAt = pty.turnFailedAt(of: foreground)
        else { return nil }
        var judged = JudgedTurnFailure(process: foreground.instance, failedAt: failedAt, finding: .unrecorded(since: now))
        if let last = judgedTurnFailures[key], last.process == judged.process, last.failedAt == failedAt { judged = last }
        switch judged.finding {
        case .cut(let at): return at
        case .settled, .unverifiedCall, .access: return nil
        case .unrecorded(let since):
            let policy = quotaPolicy(forSpace: task.profileID)
            let anyOpenUnmade = policy.destinations.contains { dest in
                let target = CodingAgent(dest.provider)
                guard target != source else { return false }
                let synthetic = QuotaHandoff(
                    from: source, to: target, stopsAt: nil, resetsAt: standing.resetsAt,
                    sourceIsUnread: false, targetIsUnread: false, window: standing.leading?.window,
                    targetModel: dest.model, targetModelGroup: dest.modelGroup
                )
                return !quotaHandoffLog.hasMade(synthetic, taskID: key)
            }
            if !anyOpenUnmade {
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
        let openIDs = Set(workspaces.map(\.id))
        judgedTurnFailures = judgedTurnFailures.filter { id, _ in
            let wsID = id.split(separator: ":", maxSplits: 1).first.map(String.init) ?? id
            return openIDs.contains(wsID)
        }
        judgedTurnFailures[key] = judged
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
        chosenAt: QuotaHandoffMoment? = nil, role explicitRole: QuotaContinuityRole? = nil
    ) -> Bool {
        let (snapshot, now) = (ProcessSnapshot(), Date().timeIntervalSince1970)
        let role = explicitRole ?? quotaRole(of: task)
        guard role != .cloud else { return false }
        let policy = SpaceDefaultsStore.defaults(forSpace: source.space).quotaContinuityPolicy
        let isAllowed: Bool
        if chosenAt == nil {
            let destAllowed = handoff.to.quotaProvider.map { provider in
                policy.destinations.contains { $0.provider == provider && $0.model == handoff.targetModel }
            } ?? false
            isAllowed = policy.mode == .automatic && policy.isRoleAuthorized(role) && destAllowed && task.quotaPreference != .pinned
                && handoff.isStillCertain(standings: planStandings, now: now)
        } else if source.process == nil {
            isAllowed = handoff.to == .agy ? true : QuotaHandoff.isOpen(handoff.to, standings: planStandings)
        } else {
            isAllowed = handoff.refusal(standings: planStandings, now: now) == nil
        }
        guard isAllowed, !snapshot.isEmpty, !cloudHolds(task),
              transferHold(task, column: column, snapshot: snapshot) == nil,
              change(since: source, of: task, in: column, snapshot: snapshot) == nil else { return false }
        let moment = Self.handoffMoment(of: column, snapshot: snapshot)
        // Stopped for this switch, words typed as it ended stay on screen.
        if moment == .gone { return source.process == nil || column.pty?.leftDraft == false }
        guard let front = column.pty?.foregroundProcess(snapshot: snapshot), front.instance == source.process,
              source.session == nil || sourceSession(column, front: front) == source.session else { return false }
        if chosenAt == nil, handoff.from == .claude, column.isClaudeOnOtherAccount(foregroundProcess: front) { return false }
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
        source: QuotaHandoffSource, byUser: Bool, approved: QuotaTransfer? = nil,
        attempted: [CodingAgent]? = nil, skippedReasons: [String] = [], role explicitRole: QuotaContinuityRole? = nil
    ) {
        compactsAtTurnEnd[column.id] = nil
        let (from, to) = (QuotaHandoff.name(handoff.from), QuotaHandoff.name(handoff.to))
        let snapshot = ProcessSnapshot()
        guard let worker = column.agentUUID else { return }
        let role = explicitRole ?? quotaRole(of: task)
        guard role != .cloud, !cloudHolds(task) else {
            return showToast("This task runs on Nirux Cloud. Resume Here first.", tone: .error)
        }
        if moment == .asked { return showToast(QuotaHold.question.description) }
        if byUser, moment == .atRest(interrupted: true), let pty = column.pty,
           let front = pty.foregroundProcess(snapshot: snapshot), pty.turnFailureCause(of: front, snapshot: snapshot) == .unverifiedCall {
            return showToast(QuotaHold.effect.description, tone: .error)
        }
        if let hold = transferHold(task, column: column, snapshot: snapshot) {
            return showToast(hold.description, tone: .error)
        }
        var origin = source
        if let front = column.pty?.foregroundProcess(snapshot: snapshot) {
            origin.session = sourceSession(column, front: front)
            origin.failedAt = column.pty?.turnFailedAt(of: front)
        }
        let key = QuotaTransfer.journalKey(task: task.id, worker: worker, role: role)
        let existingIncident = transfers.waits[key]?.id
        let transfer = approved ?? QuotaTransfer(
            id: UUID(), incidentID: existingIncident, task: task.id, worker: worker, mission: task.missionID,
            source: origin, handoff: handoff, automatic: !byUser, started: Date().timeIntervalSince1970,
            attempted: attempted ?? [handoff.from], role: role, skippedReasons: skippedReasons
        )
        resumeTask(task, with: TaskAgentChoice(agent: handoff.to, model: handoff.targetModel), targetColumn: column, transfer: transfer, stillAllowed: { [weak self, weak task, weak column] in
            guard let self, let task, let column else { return false }
            return transferIsCurrent(transfer, task: task, column: column)
                && stillStands(handoff, of: task, in: column, source: transfer.source, chosenAt: byUser ? moment : nil, role: transfer.role)
        }) { [weak self, weak task, weak column] message, failed in
            guard let self, let task else { return }
            if failed, let column {
                if message == QuotaHold.access.description { judgedTurnFailures[key]?.finding = .access }
                if let saved = transfers.record(forTask: task.id, worker: transfer.worker), saved.id == transfer.id {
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
                    // Clean failure before anything was sent: if automatic and another allowed destination
                    // exists, offer recovery or let the next pass inspect without ever replaying an uncertain send.
                    quotaHandoffs[task.id] = .failed(handoff, column: column.id)
                } else if !byUser, message == QuotaHold.access.description,
                          self.hasNextAutomaticDestination(after: transfer, for: task, snapshot: snapshot) {
                    // This destination failed access/permissions before stopping the source: mark it attempted
                    // and leave the turn open so the next allowed destination (e.g. agy) can be evaluated.
                    var updatedAttempted = transfer.attempted
                    if !updatedAttempted.contains(handoff.to) { updatedAttempted.append(handoff.to) }
                    let now = Date().timeIntervalSince1970
                    let wait = QuotaWait(
                        id: transfer.incidentID, task: task.id, space: task.profileID, worker: transfer.worker,
                        source: handoff.from, sourceProcess: transfer.source.process, sourceSession: transfer.source.session,
                        sourceFailedAt: transfer.source.failedAt, sourceResetsAt: handoff.resetsAt, attempted: updatedAttempted,
                        waitingSince: now, nextCheckAt: nil, lastCheckedAt: now, needsRecheck: false,
                        code: "hold:access", reason: message,
                        skippedReasons: transfer.skippedReasons + ["\(to): \(message)"], role: transfer.role
                    )
                    transfers.recordWait(wait)
                    judgedTurnFailures[key]?.finding = .cut(at: transfer.source.failedAt ?? now)
                    return updateSidebar()
                } else if !byUser, !stillStands(handoff, of: task, in: column, source: source, role: transfer.role) {
                    // Called off before anything stopped, it may come back.
                    quotaHandoffLog.giveBack(handoff, taskID: key)
                    judgedTurnFailures[key] = nil
                    return updateSidebar()
                } else if byUser, approved == nil, [.draft, .busy].contains(moment), change(since: source, of: task, in: column, snapshot: snapshot) == nil {
                    // Typed or sent meanwhile: the switch waits for it.
                    quotaHandoffs[task.id] = .queued(handoff, source)
                    return updateSidebar()
                }
            } else if !failed {
                quotaHandoffs[task.id] = nil
                transfers.clearWait(for: key)
            }
            let back = handoff.resetsAt.map { " \(from) is back " + ClaudeUsageLimits.atClockText($0, now: Date().timeIntervalSince1970, calendar: .current) + "." }
            let access = transfers.record(forTask: task.id, worker: transfer.worker)?.access == .unknown
                ? " It starts read-only: Nirux couldn’t read what \(from) was allowed to change." : ""
            showToast(failed ? message : "“\(task.title)” continues with \(to) in a new conversation.\(access)\(back ?? "")", tone: failed ? .error : .info)
            updateSidebar()
        }
    }

    private func hasNextAutomaticDestination(after transfer: QuotaTransfer, for task: WorkspaceState, snapshot: ProcessSnapshot) -> Bool {
        let policy = quotaPolicy(forSpace: task.profileID)
        guard policy.mode == .automatic else { return false }
        var tried = Set(transfer.attempted.compactMap(\.quotaProvider))
        if let current = transfer.handoff.to.quotaProvider { tried.insert(current) }
        return policy.destinations.contains { !tried.contains($0.provider) }
    }

    /// What `defaults`' agent gives way to for a new task: the first allowed
    /// destination with verified fresh room while the default's limit is full,
    /// where the space is in automatic mode. An explicit choice always wins.
    func agentSelectionForNewTasks(_ defaults: SpaceDefaults) -> TaskAgentSelection {
        let base = TaskAgentSelection(agent: defaults.taskAgent, model: nil)
        let policy = defaults.quotaContinuityPolicy
        guard policy.mode == .automatic else { return base }
        let now = Date().timeIntervalSince1970
        guard let sourceStanding = planStandings.first(where: { $0.agent == defaults.taskAgent }),
              sourceStanding.outlook == .out, sourceStanding.leading?.stale == false else { return base }
        let env = defaults.shellEnvironment
        for destination in policy.destinations {
            let target = CodingAgent(destination.provider)
            guard target != defaults.taskAgent else { continue }
            let status = QuotaHandoff.candidateStatus(
                for: destination, standings: planStandings, environment: env, activeDestinations: [], now: now
            ).status
            if status == .ready {
                return TaskAgentSelection(agent: target, model: destination.model)
            }
        }
        return base
    }

    func agentForNewTasks(_ defaults: SpaceDefaults) -> CodingAgent {
        agentSelectionForNewTasks(defaults).agent
    }

    /// Grouped summary of affected tasks across spaces for the quota popover.
    func quotaPopoverSummary() -> QuotaPopoverSummary? {
        let snapshot = ProcessSnapshot()
        let activeTransfers = transfers.records.values.filter { $0.phase.holdsMail }
        let waitingCount = transfers.waits.count
        let uncertainCount = activeTransfers.filter { $0.phase == .uncertain }.count
        let inFlightCount = activeTransfers.filter { $0.phase == .stopping || $0.phase == .launching || $0.phase == .accepted }.count
        let askCount = workspaces.reduce(0) { sum, task in
            let policy = quotaPolicy(forSpace: task.profileID)
            guard policy.mode == .ask else { return sum }
            let now = Date().timeIntervalSince1970
            return sum + quotaTargets(of: task, snapshot: snapshot).filter { col, role in
                guard policy.isRoleAuthorized(role), let worker = col.agentUUID,
                      !workerIsReserved(task.id, worker: worker),
                      transfers.wait(forTask: task.id, worker: worker) == nil else { return false }
                let moment = Self.handoffMoment(of: col, snapshot: snapshot)
                return evaluateQuotaDecision(of: task, column: col, moment: moment, snapshot: snapshot, now: now, role: role)?.result.action == .ask
            }.count
        }
        let needsDecision = uncertainCount + askCount
        let total = waitingCount + inFlightCount + needsDecision
        let activePolicy = quotaPolicy(forSpace: activeProfileID)
        var parts: [String] = []
        if inFlightCount > 0 { parts.append("\(inFlightCount) continuing") }
        if waitingCount > 0 { parts.append("\(waitingCount) waiting") }
        if needsDecision > 0 { parts.append("\(needsDecision) \(needsDecision == 1 ? "decision" : "decisions")") }
        return QuotaPopoverSummary(
            modeLabel: activePolicy.mode.displayName,
            detail: parts.isEmpty ? nil : parts.joined(separator: " · "),
            hasWaiting: waitingCount > 0,
            affectedCount: total
        )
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
