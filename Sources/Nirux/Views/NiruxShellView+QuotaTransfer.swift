import AppKit

extension NiruxShellView {
    func workerIsReserved(_ id: String) -> Bool {
        resumingTasks.contains(id) || transfers.holds(id)
    }

    func transferIsCurrent(_ transfer: QuotaTransfer, task: WorkspaceState, column: ColumnState) -> Bool {
        !task.isClosing && !task.isInactive && !task.isResident && task.squad == nil && !cloudHolds(task)
            && task.profileID == transfer.source.space && task.missionID == transfer.mission
            && column.agentUUID == transfer.worker && !column.isClosing && task.columns.contains(where: { $0 === column })
            && !transfer.revoked && (!transfer.automatic || SpaceDefaultsStore.defaults(forSpace: task.profileID).continuesAtPlanLimit)
    }

    func restoreTransfers(snapshot: ProcessSnapshot) {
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
    }

    func reconcileStop(_ record: QuotaTransfer, snapshot: ProcessSnapshot) {
        guard !snapshot.isEmpty, !resumingTasks.contains(record.task),
              record.source.process.map({ !snapshot.contains($0) }) ?? true,
              let task = workspaces.first(where: { $0.id == record.task }),
              let column = task.columns.first(where: { $0.agentUUID == record.worker }),
              transfers.change(record, to: .stopped) else { return }
        quotaHandoffs[record.task] = .failed(record.handoff, column: column.id)
    }

    func takeQuotaReceipt(_ applied: AgentHookCenter.AppliedEvent, snapshot: ProcessSnapshot) {
        let (task, column) = (applied.resolution.workspace, applied.resolution.column)
        guard let record = transfers.records[task.id], record.phase.holdsMail,
              let front = column.pty?.foregroundProcess(snapshot: snapshot),
              let emitter = applied.event.emitterProcess,
              let session = record.receipt(applied.event, foreground: front, ownsEmitter: snapshot.ownsEmitter(emitter, foreground: front))
        else { return }
        acceptTransfer(record, task: task, column: column, front: front, session: session, snapshot: snapshot)
    }

    func checkQuotaLaunch(_ task: WorkspaceState, column: ColumnState, snapshot: ProcessSnapshot) {
        guard var record = transfers.records[task.id], record.phase == .launching else { return }
        guard transferIsCurrent(record, task: task, column: column) else {
            _ = transfers.change(record, to: .uncertain) { $0.revoked = true }
            return
        }
        guard let front = column.pty?.foregroundProcess(snapshot: snapshot), front.interactiveAgent == record.handoff.to else { return }
        if record.process == nil {
            guard transfers.change(record, to: .launching, update: { $0.process = front.instance }) else { return }
            record.process = front.instance
        }
        guard record.process == front.instance, front.interactiveAgent == .codex, CodexLaunch.prompt(of: front) == record.prompt else { return }
        let paths = Set(Self.rollouts(heldBy: front.instance, in: snapshot))
        guard paths.count == 1, let path = paths.first else { return }
        let thread = String(path.dropLast(".jsonl".count).suffix(36))
        guard let data = RegularFileRead.read(URL(fileURLWithPath: path), maxBytes: 512 * 1024).contents,
              record.codexReceipt(in: data, thread: thread) else { return }
        _ = column.captureCodexSession(sessionID: thread, soleInputDigest: CodexLaunch.promptDigest(record.prompt),
                                       emitterProcess: front.instance, snapshot: snapshot)
        acceptTransfer(record, task: task, column: column, front: front, session: thread, snapshot: snapshot)
    }

    private func acceptTransfer(
        _ transfer: QuotaTransfer, task: WorkspaceState, column: ColumnState, front: ForegroundProcess, session: String, snapshot: ProcessSnapshot
    ) {
        let bound = front.interactiveAgent == .codex ? column.provenCodexSessionID(of: front) : column.claudeSessionID(of: front)
        guard bound == session, transferIsCurrent(transfer, task: task, column: column),
              transfer.source.process.map({ !snapshot.contains($0) }) ?? true,
              transfers.change(transfer, to: .accepted, update: {
                  $0.process = front.instance
                  $0.conversation = session
              }), let accepted = transfers.records[task.id] else { return }
        guard saveState(snapshot: snapshot),
              MissionStore.shared.resumeWorker(workspaceID: task.id, agentUUID: accepted.worker, missionID: accepted.mission, as: accepted.handoff.to),
              transfers.change(accepted, to: .committed) else {
            _ = transfers.change(accepted, to: .uncertain)
            return
        }
        let line = accepted.transition + (accepted.automatic ? " · Plan limit" : " · Continued once")
        recordThread([.init(time: Date().timeIntervalSince1970, kind: .status, text: line, ref: accepted.id.uuidString)], of: task)
        quotaPreviews[task.id] = nil
        typeMissionMessagesSoon()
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
        if let judged = judgedTurnFailures[task.id], judged.finding == .unverifiedCall,
           let front = column.pty?.foregroundProcess(snapshot: snapshot), front.instance == judged.process,
           column.pty?.turnFailedAt(of: front) == judged.failedAt { return .effect }
        return nil
    }
}

extension TaskResumeHandover {
    @MainActor static func quotaPrompt(
        _ transfer: QuotaTransfer, task: WorkspaceState, previous: AgentSessionRecord?, missions: [Mission], context: [String]
    ) -> String {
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
