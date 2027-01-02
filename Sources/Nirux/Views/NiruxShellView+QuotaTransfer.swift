import AppKit
import NiruxCore

extension NiruxShellView {
    func workerIsReserved(_ id: String, worker: String? = nil) -> Bool {
        if let worker {
            let seatKey = "\(id):\(worker)"
            return resumingTasks.contains(id) || resumingTasks.contains(seatKey) || transfers.holds(id, worker: worker)
        }
        return resumingTasks.contains(id)
            || resumingTasks.contains(where: { $0.hasPrefix(id + ":") })
            || transfers.holds(id)
    }

    var activeQuotaDestinations: Set<QuotaProvider> {
        transfers.activeDestinations.union(reservingQuotaDestinations.values)
    }

    func transferIsCurrent(_ transfer: QuotaTransfer, task: WorkspaceState, column: ColumnState) -> Bool {
        let policy = SpaceDefaultsStore.defaults(forSpace: task.profileID).quotaContinuityPolicy
        let currentRole = quotaRole(of: task)
        guard currentRole == transfer.role, currentRole != .cloud else { return false }
        let destinationAllowed = !transfer.automatic || (
            policy.mode == .automatic
                && policy.isRoleAuthorized(transfer.role)
                && task.quotaPreference != .pinned
                && transfer.handoff.to.quotaProvider.map { target in
                    policy.destinations.contains { $0.provider == target && $0.model == transfer.handoff.targetModel }
                } ?? false
        )
        if transfer.role == .lead {
            guard leadWorkspace(inSpace: task.profileID) === task, task.leadTerminal === column else { return false }
        }
        if transfer.role == .squad || transfer.role == .keptSquad {
            let owner = task.squad != nil ? task : squadOwner(of: task, agentUUID: transfer.worker)
            guard let owner, !owner.isClosing, !owner.isInactive,
                  owner.squad?.member(transfer.worker) != nil else { return false }
        }
        return !task.isClosing && !task.isInactive && !cloudHolds(task)
            && task.profileID == transfer.source.space && task.missionID == transfer.mission
            && column.agentUUID == transfer.worker && !column.isClosing && task.columns.contains(where: { $0 === column })
            && !transfer.revoked && destinationAllowed
    }

    func restoreTransfers(snapshot: ProcessSnapshot) {
        let now = Date().timeIntervalSince1970
        for record in transfers.records.values where record.phase != .committed {
            guard let task = workspaces.first(where: { $0.id == record.task }),
                  let column = task.columns.first(where: { $0.agentUUID == record.worker }) else { continue }
            switch record.phase {
            case .stopping: reconcileStop(record, snapshot: snapshot)
            case .stopped, .released:
                if Self.handoffMoment(of: column, snapshot: snapshot) == .gone {
                    quotaHandoffs[task.id] = .failed(record.handoff, column: column.id)
                }
            case .launching, .accepted:
                _ = transfers.change(record, to: .uncertain)
            case .committed, .uncertain: break
            }
        }
        // Durable waits survive relaunch; drop waits for closed workspaces and mark expired resets for fresh recheck.
        for wait in transfers.waits.values {
            guard workspaces.contains(where: { $0.id == wait.task && !$0.isClosing && !$0.isInactive }) else {
                transfers.clearWait(for: wait.journalKey)
                continue
            }
            if let next = wait.nextCheckAt, now >= next {
                transfers.markRecheckNeeded(for: wait.journalKey, at: now)
            }
        }
    }

    func reconcileStop(_ record: QuotaTransfer, snapshot: ProcessSnapshot) {
        guard !snapshot.isEmpty, !resumingTasks.contains(record.journalKey), !resumingTasks.contains(record.task),
              record.source.process.map({ !snapshot.contains($0) }) ?? true,
              let task = workspaces.first(where: { $0.id == record.task }),
              let column = task.columns.first(where: { $0.agentUUID == record.worker }),
              transfers.change(record, to: .stopped) else { return }
        quotaHandoffs[record.task] = .failed(record.handoff, column: column.id)
    }

    func takeQuotaReceipt(_ applied: AgentHookCenter.AppliedEvent, snapshot: ProcessSnapshot) {
        let (task, column) = (applied.resolution.workspace, applied.resolution.column)
        guard let record = transfers.record(forTask: task.id, worker: column.agentUUID), record.phase.holdsMail,
              let front = column.pty?.foregroundProcess(snapshot: snapshot),
              let emitter = applied.event.emitterProcess,
              let session = record.receipt(applied.event, foreground: front, ownsEmitter: snapshot.ownsEmitter(emitter, foreground: front))
        else { return }
        acceptTransfer(record, task: task, column: column, front: front, session: session, snapshot: snapshot)
    }

    func checkQuotaLaunch(_ task: WorkspaceState, column: ColumnState, snapshot: ProcessSnapshot) {
        guard var record = transfers.record(forTask: task.id, worker: column.agentUUID), record.phase == .launching else { return }
        guard transferIsCurrent(record, task: task, column: column) else {
            _ = transfers.change(record, to: .uncertain) { $0.revoked = true }
            return
        }
        guard let front = column.pty?.foregroundProcess(snapshot: snapshot), front.interactiveAgent == record.handoff.to else { return }
        if record.process == nil {
            guard transfers.change(record, to: .launching, update: { $0.process = front.instance }) else { return }
            record.process = front.instance
        }
        guard record.process == front.instance else { return }
        if front.interactiveAgent == .codex {
            guard CodexLaunch.prompt(of: front) == record.prompt else { return }
            let paths = Set(Self.rollouts(heldBy: front.instance, in: snapshot))
            guard paths.count == 1, let path = paths.first else { return }
            let thread = String(path.dropLast(".jsonl".count).suffix(36))
            guard let data = RegularFileRead.read(URL(fileURLWithPath: path), maxBytes: 512 * 1024).contents,
                  record.codexReceipt(in: data, thread: thread) else { return }
            _ = column.captureCodexSession(sessionID: thread, soleInputDigest: CodexLaunch.promptDigest(record.prompt),
                                           emitterProcess: front.instance, snapshot: snapshot)
            acceptTransfer(record, task: task, column: column, front: front, session: thread, snapshot: snapshot)
        } else if front.interactiveAgent == .agy {
            // Live agy PID alone is insufficient: require hook-bound conversation ID AND matching launch prompt.
            guard AgyLaunch.prompt(of: front) == record.prompt,
                  let session = column.boundAgySessionID(of: front.instance), UUID(uuidString: session) != nil else { return }
            acceptTransfer(record, task: task, column: column, front: front, session: session, snapshot: snapshot)
        }
    }

    private func acceptTransfer(
        _ transfer: QuotaTransfer, task: WorkspaceState, column: ColumnState, front: ForegroundProcess, session: String, snapshot: ProcessSnapshot
    ) {
        let bound: String? = switch front.interactiveAgent {
        case .codex: column.provenCodexSessionID(of: front)
        case .claude: column.claudeSessionID(of: front)
        case .agy: column.boundAgySessionID(of: front.instance)
        default: nil
        }
        let now = Date().timeIntervalSince1970
        guard bound == session, transferIsCurrent(transfer, task: task, column: column),
              transfer.source.process.map({ !snapshot.contains($0) }) ?? true,
              transfers.change(transfer, to: .accepted, update: {
                  $0.process = front.instance
                  $0.conversation = session
              }), let accepted = transfers.record(forTask: task.id, worker: transfer.worker) else { return }

        // Ensure verified Codex thread is recorded in sessionLedger before wake revalidation checks it.
        if front.interactiveAgent == .codex, sessionLedger.codexSession(session, in: task.id) == nil {
            sessionLedger.record(AgentSessionObservation(
                agent: .codex, sessionID: session, event: .turnComplete, source: nil, timestamp: now,
                agentProcess: front.instance, model: AgentModels.launchModel(arguments: front.arguments),
                name: nil, cwd: task.cwd, transcriptPath: nil,
                checkout: Self.sessionCheckout(context: task.gitContext, cwd: task.cwd),
                pullRequest: task.pullInSpace.map(Self.sessionPullRequest),
                workspaceID: task.id, workspaceTitle: task.title,
                agentUUID: accepted.worker, columnIndex: task.columns.firstIndex(where: { $0 === column })
            ), spaceID: task.profileID)
        }

        // Squad identity rebinding (honoring #1476, revoking old say authority, preserving read/mail/questions/20-msg rule).
        var reboundSquadOwner: WorkspaceState?
        if accepted.role == .squad || accepted.role == .keptSquad {
            guard let newCLI = accepted.handoff.to.wakeCLI,
                  let owner = (task.squad != nil ? task : squadOwner(of: task, agentUUID: accepted.worker)),
                  !owner.isClosing, !owner.isInactive else {
                _ = transfers.change(accepted, to: .uncertain)
                return
            }
            let expected = accepted.source.session.flatMap { oldID in
                accepted.handoff.from.wakeCLI.map { Squad.Conversation(cli: $0, id: oldID) }
            }
            let next = Squad.Conversation(cli: newCLI, id: session)
            guard owner.squad?.rebindConversation(agentUUID: accepted.worker, from: expected, to: next) == true else {
                _ = transfers.change(accepted, to: .uncertain)
                return
            }
            reboundSquadOwner = owner
        }

        // Kept agent private wake revalidation (separate from Squad state, never leaked to shared threads).
        if accepted.role == .kept || accepted.role == .keptSquad {
            revalidatePersonalWakes(of: task, worker: accepted.worker, to: accepted.handoff.to, session: session, now: now)
        }

        if accepted.role == .lead {
            task.leadAgentUUID = accepted.worker
        }

        let missionOK: Bool
        if accepted.role == .local {
            missionOK = MissionStore.shared.resumeWorker(
                workspaceID: task.id, agentUUID: accepted.worker, missionID: accepted.mission, as: accepted.handoff.to
            )
        } else {
            missionOK = true
        }

        guard saveState(snapshot: snapshot), missionOK, transfers.change(accepted, to: .committed) else {
            _ = transfers.change(accepted, to: .uncertain)
            return
        }
        let line = accepted.transition + (accepted.automatic ? " · Plan limit" : " · Continued once")
        recordThread([.init(time: now, kind: .status, text: line, ref: accepted.id.uuidString)], of: task)
        quotaPreviews[task.id] = nil
        resumingTasks.remove(accepted.journalKey)
        reservingQuotaDestinations.removeValue(forKey: accepted.journalKey)
        transfers.clearWait(for: accepted.journalKey)
        if let owner = reboundSquadOwner {
            refreshSquadNoticesAfterRebind(memberUUID: accepted.worker, in: owner)
        }
        typeMissionMessagesSoon()
    }

    /// Revalidates each personal wake (`wake`, `watch`, `message`) onto the verified replacement conversation.
    /// Private wake details remain strictly inside this resident workspace.
    private func revalidatePersonalWakes(
        of task: WorkspaceState, worker: String, to agent: CodingAgent, session: String, now: TimeInterval
    ) {
        guard let cli = agent.wakeCLI else { return }
        for slot in [\WorkspaceState.wake, \.watch, \.message] {
            guard var wake = task[keyPath: slot], wake.agentUUID == nil || wake.agentUUID == worker else { continue }
            switch cli {
            case .claude:
                wake.rebind(to: .claude, thread: nil)
            case .codex:
                if UUID(uuidString: session) != nil, sessionLedger.codexSession(session, in: task.id) != nil {
                    wake.rebind(to: .codex, thread: .session(session))
                } else {
                    wake.failure = AgentWake.Failure(at: now, why: "Could not verify the new Codex thread for this wake.")
                }
            case .agy:
                if UUID(uuidString: session) != nil {
                    wake.rebind(to: .agy, thread: .session(session))
                } else {
                    wake.failure = AgentWake.Failure(at: now, why: "Could not verify the new Antigravity conversation for this wake.")
                }
            }
            task[keyPath: slot] = wake
        }
    }

    func transferHold(_ task: WorkspaceState, column: ColumnState, snapshot: ProcessSnapshot) -> QuotaDecision? {
        guard !transfers.unreadable else { return .journal }
        guard !task.isTypingMessage, !missionWaits.codexQueuing.contains(column.id), column.pty?.isPasting != true else { return .delivery }
        if let queued = queuedCodexInputs[column.id], let pty = column.pty,
           pty.foregroundProcess(snapshot: snapshot)?.instance == queued.process, !pty.startedTurn(since: queued.at, by: queued.process) {
            return .delivery
        }
        for mission in MissionStore.shared.missions where mission.childWorkspaceID == task.id || mission.parentWorkspaceID == task.id {
            if mission.waitingQuestion != nil { return .question }
            for event in mission.events where missionWaits.typing.contains(event.id) || missionWaits.handedToHooks[event.id] != nil
                || missionWaits.checkingClaims[event.id] != nil || missionWaits.unrecordedClaims[event.id] != nil {
                if Self.goesToParent(event) == (mission.parentWorkspaceID == task.id) { return .delivery }
            }
        }
        if column.pty?.agentTurnFailure?.unverifiedCall == true { return .effect }
        let failureKey = QuotaTransfer.journalKey(task: task.id, worker: column.agentUUID ?? "", role: quotaRole(of: task))
        let judged = judgedTurnFailures[failureKey] ?? judgedTurnFailures[task.id]
        if let judged, judged.finding == .unverifiedCall,
           let front = column.pty?.foregroundProcess(snapshot: snapshot), front.instance == judged.process,
           column.pty?.turnFailedAt(of: front) == judged.failedAt { return .effect }

        let front = column.pty?.foregroundProcess(snapshot: snapshot)

        // Lead-specific guards: pending dialogs, questions, drafts, Mission replies, active merge queue or notice typing.
        if task.isLead, let pty = column.pty, let front {
            let holdings = leadHoldings(task, column: column, pty: pty, foreground: front, snapshot: snapshot)
            if holdings.hasDraft { return .draft }
            if holdings.hasDialog || holdings.hasQuestion || holdings.owesMissionReply { return .question }
            if holdings.runsItsQueue { return .busy }
            if pendingLeadNotices.contains(where: { $0.workspaceID == task.id && missionWaits.typing.contains($0.id) }) {
                return .delivery
            }
        }

        // Kept-agent guards: open inter-agent questions, active talk/wake turns, terminal questions.
        if task.isResident {
            if task.asking != nil { return .question }
            if task.talkTurn != nil || column.wakeTurn != nil { return .busy }
            if let front, column.pty?.agentQuestion(foreground: front) != nil { return .question }
        }

        // Squad-seat guards (both classic and kept-agent squads): never legitimize a mismatched conversation
        // (#1476) while a process is running, and never interrupt in-flight Squad mail typing or waiter-hook claims.
        if let worker = column.agentUUID,
           let owner = (task.squad != nil ? task : squadOwner(of: task, agentUUID: worker)),
           let member = owner.squad?.member(worker) {
            if let front, !matchesSquadConversation(member, column: column, foreground: front) { return .effect }
            if let front, column.pty?.agentQuestion(foreground: front) != nil { return .question }
            if let mail = member.mail {
                let waitID = LeadNotice(
                    id: mail.id, workspaceID: task.id, agentUUID: worker, text: "", queuedAt: mail.sentAt,
                    forSessionID: nil, lifetime: .infinity, squadID: owner.id
                ).waitID
                if missionWaits.typing.contains(mail.id)
                    || missionWaits.handedToHooks[waitID] != nil
                    || missionWaits.checkingClaims[waitID] != nil
                    || missionWaits.unrecordedClaims[waitID] != nil {
                    return .delivery
                }
            }
        }
        return nil
    }
}

extension TaskResumeHandover {
    @MainActor static func quotaPrompt(
        _ transfer: QuotaTransfer, task: WorkspaceState, previous: AgentSessionRecord?, missions: [Mission], context: [String],
        leadTasks: [WorkspaceState] = [], mergeQueueRunning: Bool = false,
        squadOwner: WorkspaceState? = nil, squadHandoverFile: String? = nil
    ) -> String {
        switch transfer.role {
        case .lead:
            var lines = [
                NiruxShellView.leadRestartPrompt(for: transfer.handoff.to),
                "Handoff \(transfer.id.uuidString)"
            ]
            if let previous, previous.agent == transfer.handoff.from, previous.sessionID == transfer.source.session {
                lines.append("Previous conversation in Session History: \(previous.agent.rawValue) \(previous.sessionID).")
            }
            if transfer.source.failedAt != nil {
                lines.append("\(QuotaHandoff.name(transfer.handoff.from)) stopped mid-turn. Verify external effects independently before repeating any action.")
            }
            let openTasks = leadTasks.filter { !$0.isClosing && !$0.isInactive && !$0.isLead }.prefix(12)
            if !openTasks.isEmpty {
                lines.append("Active space tasks:")
                for item in openTasks {
                    let next = item.nextStep.flatMap { AgentText.clean(withholdingSecrets($0), maxLength: 140) }.map { " · Next: \($0)" } ?? ""
                    let blocker = item.blocker.flatMap { AgentText.clean(withholdingSecrets($0), maxLength: 140) }.map { " · Blocker: \($0)" } ?? ""
                    lines.append("- [\(item.id)] \(MissionAnswerContext.clipped(withholdingSecrets(item.title), 100)) (\(item.phase?.rawValue ?? "active"))\(next)\(blocker)")
                }
            }
            let openQuestions = missions.filter { $0.parentWorkspaceID == task.id && $0.waitingQuestion != nil }
            if !openQuestions.isEmpty {
                lines.append("Open Mission questions (preserved):")
                for mission in openQuestions.prefix(8) {
                    if let q = mission.waitingQuestion {
                        lines.append("- Question \(q.id) from \(MissionAnswerContext.clipped(withholdingSecrets(mission.branch), 80)): \(MissionAnswerContext.clipped(withholdingSecrets(q.message), 200))")
                    }
                }
            }
            if mergeQueueRunning {
                lines.append("A merge queue is active in this space; inspect merge_queue_status before changing queue state.")
            }
            lines.append("Nirux preserved open tasks, Mission questions, merge queues, agreements, and brief. Call list_tasks first and do not re-emit already pending starts, replies, questions, or queue requests.")
            return lines.map(withholdingSecrets).joined(separator: "\n")

        case .squad:
            var lines = [
                "[Nirux] Continue your squad seat in the same folder. Preserve local changes and work in progress.",
                "Handoff \(transfer.id.uuidString)"
            ]
            if let squad = squadOwner?.squad ?? task.squad, let member = squad.member(transfer.worker) {
                lines.append(squad.brief(for: member, handover: squadHandoverFile))
                if let open = squad.openQuestion {
                    lines.append("Open squad question to the user (preserved, #\(open.number)): \(MissionAnswerContext.clipped(withholdingSecrets(open.text), 200))")
                }
            }
            if let checkout = context.first { lines.append(checkout) }
            if let previous, previous.agent == transfer.handoff.from, previous.sessionID == transfer.source.session {
                lines.append("Previous conversation in Session History: \(previous.agent.rawValue) \(previous.sessionID).")
            }
            if transfer.source.failedAt != nil {
                lines.append("\(QuotaHandoff.name(transfer.handoff.from)) stopped mid-turn. Verify external effects independently before repeating any action.")
            }
            lines.append("Nirux preserved the squad thread, your read cursor, open squad questions, the 20-message pause state, and pending mail. Do not repeat messages already sent in the squad thread.")
            return lines.map(withholdingSecrets).joined(separator: "\n")

        case .kept, .keptSquad:
            var lines = [
                "[Nirux] Continue as kept agent “\(MissionAnswerContext.clipped(withholdingSecrets(task.title), 160))” in this folder. Preserve local changes and follow the repository and space instructions.",
                "Handoff \(transfer.id.uuidString)"
            ]
            lines += context
            if let pr = task.pullInSpace { lines.append("Pull request #\(pr.number)") }
            if let previous, previous.agent == transfer.handoff.from, previous.sessionID == transfer.source.session {
                lines.append("Previous conversation in Session History: \(previous.agent.rawValue) \(previous.sessionID).")
            }
            if transfer.source.failedAt != nil {
                lines.append("\(QuotaHandoff.name(transfer.handoff.from)) stopped mid-turn. Verify external effects independently before repeating any action. If uncertain, ask.")
            }
            for (label, value) in [("Goal", task.purpose), ("Reported progress", task.lastSummary), ("Blocker", task.blocker), ("Next step", task.nextStep)] {
                if let value, let clean = AgentText.clean(withholdingSecrets(value), maxLength: 600) { lines.append("\(label): \(clean)") }
            }
            let wakeCount = [task.wake, task.watch, task.message].compactMap { $0 }.count
            if wakeCount > 0 {
                lines.append("Nirux preserved and revalidated \(wakeCount) personal \(wakeCount == 1 ? "wake" : "wakes") on this conversation. Keep personal wakes private.")
            }
            if transfer.role == .keptSquad, let squad = squadOwner?.squad, let member = squad.member(transfer.worker) {
                lines.append("Squad membership preserved: \(member.name) (\(member.role)) in “\(MissionAnswerContext.clipped(withholdingSecrets(squad.shares), 120))”. Keep personal wakes and private chats out of say.")
            }
            return lines.map(withholdingSecrets).joined(separator: "\n")

        case .local, .cloud:
            var lines = ["[Nirux] Continue this task in the same folder. Preserve local changes and follow the repository and space instructions.",
                         "Handoff \(transfer.id.uuidString)",
                         "Task: " + MissionAnswerContext.clipped(withholdingSecrets(task.title), 160)]
            lines += context
            if let pr = task.pullInSpace { lines.append("Pull request #\(pr.number)") }
            if let previous, previous.agent == transfer.handoff.from, previous.sessionID == transfer.source.session {
                lines.append("Previous conversation in Session History: \(previous.agent.rawValue) \(previous.sessionID).")
            }
            if transfer.source.failedAt != nil {
                lines.append("\(QuotaHandoff.name(transfer.handoff.from)) stopped mid-turn. Verify external effects independently before repeating any action. If uncertain, ask.")
            }
            for (label, value) in [("Goal", task.purpose), ("Reported progress", task.lastSummary), ("Blocker", task.blocker), ("Next step", task.nextStep)] {
                if let value, let clean = AgentText.clean(withholdingSecrets(value), maxLength: 600) { lines.append("\(label): \(clean)") }
            }
            if task.nextStep == nil { lines.append("Next step unknown. Inspect the work and latest instructions before continuing.") }
            if let mission = missions.first(where: { $0.id == transfer.mission && $0.childWorkspaceID == task.id && $0.childAgentUUID == transfer.worker }) {
                for event in mission.events.filter({ $0.kind == .instruction && $0.childConsumedAt != nil }).suffix(3) {
                    lines.append("Parent instruction: " + MissionAnswerContext.clipped(withholdingSecrets(event.message), 400))
                }
                if let answers = MissionAnswerContext.text(for: mission, among: [mission], shown: withholdingSecrets) {
                    lines.append(MissionAnswerContext.clipped(answers, 2000))
                }
                lines.append(transfer.handoff.to == .claude ? NiruxShellView.typedAnswerMission : NiruxShellView.waitingMission)
            }
            return lines.map(withholdingSecrets).joined(separator: "\n")
        }
    }
}
