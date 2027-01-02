import AppKit
import NiruxCore

struct QuotaPreview {
    let id = UUID()
    let space: String
    var lines: [String]?
}

extension NiruxShellView {
    func preparePreview(of task: WorkspaceState) {
        let (id, space) = (task.id, task.profileID)
        guard quotaPreviews[id]?.space != space else { return }
        let preview = QuotaPreview(space: space)
        quotaPreviews[id] = preview
        TaskThread.Store.queue.async { [weak self, weak task] in
            let context = TaskResumeHandover.threadContext(workspaceID: id, spaceID: space)
            DispatchQueue.main.async { [weak self, weak task] in
                guard let self, let task, task.profileID == space, !task.isClosing, quotaPreviews[id]?.id == preview.id else { return }
                quotaPreviews[id]?.lines = context
            }
        }
    }

    func setTaskQuotaPreference(_ preference: TaskQuotaPreference?, for task: WorkspaceState) {
        let normalized = preference == .followSpace ? nil : preference
        guard task.quotaPreference != normalized else { return }
        task.quotaPreference = normalized
        if normalized == .pinned {
            transfers.clearWait(for: task.id)
            if case .queued? = quotaHandoffs[task.id] { quotaHandoffs[task.id] = nil }
        }
        saveState()
        updateSidebar()
    }

    func quotaDiagnostic(_ task: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval) -> String? {
        if transfers.unreadable { return QuotaDecision.journal.reason }
        let seatWorker = task.squad != nil && !task.isThreadOnly ? task.columns[safe: task.focusedIndex]?.agentUUID : nil
        let record = transfers.record(forTask: task.id, worker: seatWorker)
        if let record, record.phase.holdsMail { return record.diagnostic }
        if let wait = transfers.wait(forTask: task.id, worker: seatWorker) {
            let clock = wait.nextCheckAt.map { "Next check " + ClaudeUsageLimits.clockText($0, now: now, calendar: .current) }
            return [wait.diagnostic, clock].compactMap { $0 }.joined(separator: " · ")
        }
        let targetColumn: ColumnState? = if task.isLead { task.leadTerminal }
            else if task.squad != nil, !task.isThreadOnly { task.columns[safe: task.focusedIndex] ?? task.columns.first }
            else { taskWorker(task, snapshot: snapshot) }
        if let column = targetColumn,
           let evaluated = evaluateQuotaDecision(of: task, column: column, moment: Self.handoffMoment(of: column, snapshot: snapshot), snapshot: snapshot, now: now) {
            let signal = planStandings.first { $0.agent == evaluated.sourceAgent }
            let skipped = evaluated.result.skipped.isEmpty ? nil : "Skipped: " + evaluated.result.skipped.map {
                "\($0.destination.provider.shortName) (\($0.reason))"
            }.joined(separator: ", ")
            let target = evaluated.handoff.map { handoff -> String in
                let standing = planStandings.first { $0.agent == handoff.to }
                return [standing?.line ?? QuotaHandoff.name(handoff.to), handoff.targetModel, handoff.targetModelGroup, standing?.leading?.detail]
                    .compactMap { $0 }.joined(separator: " · ")
            }
            if evaluated.result.action != .stay || task.quotaPreference == .pinned || signal?.isInTrouble == true {
                return [
                    evaluated.result.code,
                    evaluated.result.reason,
                    signal?.line,
                    signal?.leading?.detail,
                    signal?.phrase(short: false, now: now, calendar: .current),
                    target,
                    skipped,
                    "Next: \(evaluated.result.nextCondition)"
                ].compactMap { $0 }.joined(separator: " · ")
            }
        }
        guard let (handoff, column, moment) = quotaHandoff(of: task, snapshot: snapshot) else {
            if let record { return record.diagnostic }
            if let worker = taskWorker(task, snapshot: snapshot), let agent = worker.pty?.runningAgent(snapshot: snapshot),
               let plan = planStandings.first(where: { $0.agent == agent && $0.isInTrouble }) {
                let others = quotaPolicy(forSpace: task.profileID).destinations.filter { CodingAgent($0.provider) != agent }
                    .map(\.displayLabel).joined(separator: ", ")
                return [plan.line, others.isEmpty ? nil : others, QuotaDecision.capacity.reason].compactMap { $0 }.joined(separator: " · ")
            }
            return nil
        }
        let result = decision(handoff, task: task, column: column, moment: moment, snapshot: snapshot, now: now)
        let signal = planStandings.first { $0.agent == handoff.from }
        let destination = planStandings.first { $0.agent == handoff.to }
        return [result.rawValue, result.reason, signal?.line, signal?.leading?.detail, signal?.phrase(short: false, now: now, calendar: .current),
                destination?.line ?? QuotaHandoff.name(handoff.to), destination?.leading?.detail]
            .compactMap { $0 }.joined(separator: " · ")
    }

    func showQuotaDetails(_ task: WorkspaceState) {
        let snapshot = ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        let seatWorker = task.squad != nil && !task.isThreadOnly ? task.columns[safe: task.focusedIndex]?.agentUUID : nil
        let record = transfers.record(forTask: task.id, worker: seatWorker)
        if record?.phase.holdsMail != true, let (handoff, column, moment) = quotaHandoff(of: task, snapshot: snapshot),
           case .atRest = moment, transferHold(task, column: column, snapshot: snapshot) == nil,
           let worker = column.agentUUID, let front = column.pty?.foregroundProcess(snapshot: snapshot) {
            let origin = QuotaHandoffSource(column: column.id, process: front.instance, space: task.profileID, since: now,
                                             failedAt: column.pty?.turnFailedAt(of: front), session: sourceSession(column, front: front))
            let transfer = QuotaTransfer(id: UUID(), task: task.id, worker: worker, mission: task.missionID, source: origin,
                                         handoff: handoff, automatic: false, started: now,
                                         attempted: attemptedProviders(of: task, source: handoff.from, now: now).map(CodingAgent.init),
                                         role: quotaRole(of: task))
            return preview(transfer, task: task, column: column, moment: moment)
        }
        let alert = NSAlert()
        alert.messageText = "Quota handoff · \(task.title)"
        alert.informativeText = quotaDiagnostic(task, snapshot: snapshot, now: now)
            ?? "No handoff yet. See the quota rings for current readings."
        if let record {
            let time = Date(timeIntervalSince1970: record.started).formatted(date: .abbreviated, time: .shortened)
            let label = record.conversation != nil ? "Received" : record.sentAt == nil ? "Prepared" : "Possibly sent"
            let lines = ["\(time) · \(record.transition)", record.conversation.map { "Conversation \($0)" }, label, record.prompt]
            alert.accessoryView = Self.handoverText(lines.compactMap { $0 }.joined(separator: "\n"))
        } else if let (_, column, _) = quotaHandoff(of: task, snapshot: snapshot) {
            preparePreview(of: task)
            let lines = (quotaPreviews[task.id]?.lines ?? []) + [task.purpose, task.lastSummary, task.nextStep].compactMap { $0 }
            if !lines.isEmpty { alert.accessoryView = Self.handoverText(lines.map(TaskResumeHandover.withholdingSecrets).joined(separator: "\n")) }
            if column.pty?.hasPromptDraft == true { alert.informativeText += " Draft text stays in the terminal." }
        }
        alert.addButton(withTitle: "Done")
        if let record, record.phase == .uncertain, canRelease(record, in: task, snapshot: snapshot) {
            alert.informativeText += " Only release this hold after checking the other session and any command effects. Nothing will be resent."
            alert.addButton(withTitle: "I Checked — Release Hold")
            guard runModal(alert) == .alertSecondButtonReturn, canRelease(record, in: task, snapshot: ProcessSnapshot()),
                  transfers.change(record, to: .released),
                  let column = task.columns.first(where: { $0.agentUUID == record.worker }) else { return }
            quotaHandoffs[task.id] = .failed(record.handoff, column: column.id)
            updateSidebar()
            return
        }
        if transfers.waits[task.id] != nil {
            alert.addButton(withTitle: "Recheck Quotas")
            if runModal(alert) == .alertSecondButtonReturn {
                recheckWaitingQuotaHandoffs()
            }
            return
        }
        let pinTitle = task.quotaPreference == .pinned ? "Follow Space Policy" : "Keep Current Agent"
        alert.addButton(withTitle: pinTitle)
        if runModal(alert) == .alertSecondButtonReturn {
            setTaskQuotaPreference(task.quotaPreference == .pinned ? .followSpace : .pinned, for: task)
        }
    }

    private func preview(_ transfer: QuotaTransfer, task: WorkspaceState, column: ColumnState, moment: QuotaHandoffMoment) {
        let cwd = task.cwd
        Self.offMain({
            let thread = TaskThread.Store.queue.sync {
                TaskResumeHandover.threadContext(workspaceID: transfer.task, spaceID: transfer.source.space)
            }
            return [TaskResumeHandover.checkout(cwd)] + TaskResumeHandover.wholeRequest(in: cwd) + thread
        }) { [weak self, weak task, weak column] context in
            guard let self, let task, let column, task.cwd == cwd, !workerIsReserved(task.id),
                  transferIsCurrent(transfer, task: task, column: column) else { return }
            let snapshot = ProcessSnapshot()
            guard let (current, worker, resting) = quotaHandoff(of: task, snapshot: snapshot), current == transfer.handoff,
                  worker === column, resting == moment else { return }
            let previous = previousSession(of: task, agentUUID: transfer.worker)
            var approved = transfer
            approved.prompt = TaskResumeHandover.quotaPrompt(transfer, task: task, previous: previous, missions: MissionStore.shared.missions, context: context)
            let alert = NSAlert()
            alert.messageText = transfer.transition
            alert.informativeText = quotaDiagnostic(task, snapshot: snapshot, now: Date().timeIntervalSince1970) ?? ""
            alert.accessoryView = Self.handoverText(approved.prompt)
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Continue Once")
            let pinTitle = task.quotaPreference == .pinned ? "Follow Space Policy" : "Keep Current Agent"
            alert.addButton(withTitle: pinTitle)
            let response = runModal(alert)
            if response == .alertThirdButtonReturn {
                setTaskQuotaPreference(task.quotaPreference == .pinned ? .followSpace : .pinned, for: task)
                return
            }
            guard response == .alertSecondButtonReturn, !workerIsReserved(task.id), task.cwd == cwd,
                  hooksReadBeforeTyping(), MissionEventCenter.shared.drain() else { return }
            startHandoff(current, of: task, column: column, moment: moment, source: transfer.source, byUser: true, approved: approved)
        }
    }

    private func canRelease(_ record: QuotaTransfer, in task: WorkspaceState, snapshot: ProcessSnapshot) -> Bool {
        guard !snapshot.isEmpty, !resumingTasks.contains(task.id), !cloudHolds(task),
              let column = task.columns.first(where: { $0.agentUUID == record.worker }),
              Self.handoffMoment(of: column, snapshot: snapshot) == .gone else { return false }
        return [record.process, record.source.process].compactMap { $0 }.allSatisfy { !snapshot.contains($0) }
    }

    static func handoverText(_ words: String) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame.size = NSSize(width: 460, height: 236)
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isRichText = false
            text.font = .systemFont(ofSize: NSFont.systemFontSize)
            text.textContainerInset = NSSize(width: 6, height: 6)
            text.string = words
        }
        return scroll
    }
}
