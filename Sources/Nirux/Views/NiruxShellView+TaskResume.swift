import AppKit

extension NiruxShellView {
    func taskWorker(_ task: WorkspaceState, snapshot: ProcessSnapshot) -> ColumnState? {
        let terminals = task.columns.filter { $0.pty != nil && !$0.isClosing }
        if let missionID = task.missionID {
            guard let mission = MissionStore.shared.missions.first(where: { $0.id == missionID && $0.childWorkspaceID == task.id })
            else { return nil }
            return terminals.first { $0.agentUUID == mission.childAgentUUID }
        }
        let agents = terminals.filter { $0.runningOrDeferredAgent(snapshot: snapshot)?.isLaunchable == true }
        if agents.count == 1 { return agents.first }
        if agents.isEmpty, case .failed(_, let columnID)? = quotaHandoffs[task.id] { return terminals.first { $0.id == columnID } }
        return terminals.count == 1 ? terminals.first : nil
    }

    func showResumeTask(_ task: WorkspaceState) {
        let snapshot = ProcessSnapshot()
        _ = MissionStore.shared.ensureLoaded()
        let current = taskWorker(task, snapshot: snapshot)?.runningOrDeferredAgent(snapshot: snapshot)
        let agents = CodingAgent.launchable.filter { $0 != current }
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.addItems(withTitles: agents.map(\.productName))
        picker.setAccessibilityLabel("New agent")
        let model = NSTextField()
        model.placeholderString = "Model ID (blank for default)"
        model.setAccessibilityLabel("Model ID")
        let fields = NSStackView(views: [picker, model])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.spacing = 8
        fields.frame.size = NSSize(width: 310, height: 60)
        model.widthAnchor.constraint(equalToConstant: 310).isActive = true
        let alert = NSAlert()
        alert.messageText = "Resume “\(task.title)” with another agent?"
        alert.informativeText = "The current agent stops. The new agent gets the handover in this terminal. "
            + (current == .grok ? "Use /resume in Grok Build to reopen its conversation." : "The previous conversation stays in Session History.")
        alert.accessoryView = fields
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Resume")
        guard runModal(alert) == .alertSecondButtonReturn, let agent = agents[safe: picker.indexOfSelectedItem] else { return }
        switch TaskAgentChoice.parse(["agent": agent.rawValue, "model": model.stringValue]) {
        case .failure(let problem): showToast(problem.localizedDescription, tone: .error)
        case .success(let choice):
            resumeTask(task, with: choice, interactive: true) { [weak self] message, failed in
                self?.showToast(message, tone: failed ? .error : .info)
            }
        }
    }

    /// `freshStart`: the same CLI may take over, in a new conversation.
    /// `opening`: what its prompt says first, instead of continuing (a wake's).
    /// `notes`: what the replacement must know of the switch.
    func resumeTask(
        _ task: WorkspaceState, with choice: TaskAgentChoice, interactive: Bool = false, freshStart: Bool = false,
        wakeWorker: ColumnState? = nil, session: String? = nil, opening: String? = nil, openingSource: AgentNoteSource.Context? = nil,
        notes: [String] = [], stillAllowed: @escaping @MainActor () -> Bool = { true }, answer: @escaping LeadAnswer
    ) {
        guard !task.isClosing, !task.isInactive, workspaces.contains(where: { $0 === task }), Self.isTask(task),
              Self.existingDirectory(task.cwd) != nil else { return answer("The task or its folder is no longer open.", true) }
        guard !resumingTasks.contains(task.id) else { return answer("This task is already switching CLI.", true) }
        guard !cloudHolds(task) else { return answer("This task runs on Nirux Cloud. Resume Here first.", true) }
        let store = MissionStore.shared
        let snapshot = ProcessSnapshot()
        guard store.ensureLoaded(),
              let column = taskWorker(task, snapshot: snapshot), let uuid = column.agentUUID, let pty = column.pty
        else { return answer("Nirux couldn’t identify the task’s worker terminal and Mission.", true) }
        guard !column.isRestartingShell, pty.shellPID != nil || pty.hasExited || column.isAwaitingResume else {
            return answer("The terminal is starting. Try again once it opens.", true)
        }
        let foreground = pty.foregroundProcess(snapshot: snapshot)
        let current = column.runningOrDeferredAgent(snapshot: snapshot)
        if let wakeWorker, wakeWorker !== column || (current != nil && current != choice.agent) {
            return answer("The wake’s worker terminal changed.", true)
        }
        if let refusal = Self.taskSwitchRefusal(
            current: current, choice: choice.agent, awaitingResume: column.isAwaitingResume, freshStart: freshStart, readOnly: task.readOnly
        ) {
            return answer(refusal, true)
        }
        guard !snapshot.isEmpty || column.isAwaitingResume || pty.hasExited else {
            return answer("Nirux couldn’t read the terminal’s running processes. Try again.", true)
        }
        if let foreground, foreground.instance.pid != pty.shellPID, current?.isLaunchable != true {
            return answer("The worker terminal runs \(foreground.name). Finish it before switching CLI.", true)
        }

        let environment = task.terminalEnvironment(agentUUID: uuid)
        let missingCLI = "Install \(choice.agent.productName) or add its \(choice.agent.rawValue) executable to PATH, then retry the handover."
        guard let executable = sideEffects.taskExecutable(choice.agent, environment) else { return answer(missingCLI, true) }

        let (id, spaceID) = (task.id, task.profileID)
        resumingTasks.insert(id)
        let finish: LeadAnswer = { [self] message, failed in
            resumingTasks.remove(id)
            typeMissionMessages()
            answer(message, failed)
        }
        guard hooksReadBeforeTyping(), MissionEventCenter.shared.drain() else {
            return finish("Nirux is reading the latest Mission events. Try again.", true)
        }
        let draftRefusal = "“\(task.title)” has an unsent draft. The user can send it from the terminal before you retry, "
            + "or choose Resume with… on the task to discard it explicitly."
        let approvedDraft = pty.taskResumeDraft
        if approvedDraft != nil {
            guard interactive else { return finish(draftRefusal, true) }
            guard confirmDestructiveClose(message: "Discard the draft in “\(task.title)”?",
                                          details: ["Switching agents permanently deletes this unsent draft."],
                                          confirmTitle: "Discard Draft and Resume")
            else { return finish("Kept the draft and the current worker.", false) }
        }
        let previous = previousSession(of: task, agentUUID: uuid)
        Self.offMain({
            session == nil ? TaskResumeHandover.localContext(workspaceID: id, spaceID: spaceID, previous: previous) : []
        }) { [self] context in
            let latest = ProcessSnapshot()
            guard stillAllowed(), !task.isClosing, !task.isInactive, task.profileID == spaceID, workspaces.contains(where: { $0 === task }),
                  taskWorker(task, snapshot: latest) === column, column.pty === pty, !column.isRestartingShell,
                  pty.foregroundProcess(snapshot: latest)?.instance == foreground?.instance,
                  Self.existingDirectory(task.cwd) != nil else { return finish("The task changed before the switch. Try again.", true) }
            let prompt = session == nil ? TaskResumeHandover.prompt(
                task: task, previous: previous, agent: choice.agent, missions: store.missions, thread: notes + context, opening: opening
            ) : nil
            guard let agentLaunch = Self.launch(of: choice.agent, resume: session.map(AgentResumeTarget.session), model: choice.model, in: task) else {
                return finish("Choose a CLI Nirux can launch.", true)
            }
            if session != nil, agentLaunch.openingElsewhere(Self.liveSessionIDs(in: workspaces)) != agentLaunch {
                return finish("Another terminal holds this \(choice.agent == .codex ? "Codex thread" : "conversation").", true)
            }
            let command = freshAgentCommand(
                agentLaunch, in: task, column: column, launchDirectory: task.cwd,
                worktreeBranch: task.gitBranch, handoverPrompt: prompt, executablePath: executable
            )
            sideEffects.restartTaskTerminal(column, command + " || exit 1", {
                guard stillAllowed() else {
                    finish("The task changed before the switch. Try again.", true)
                    return false
                }
                guard AgentCLILocator.isExecutableFile(executable) else {
                    finish(missingCLI, true)
                    return false
                }
                if let draft = pty.taskResumeDraft, draft != approvedDraft {
                    finish(draftRefusal, true)
                    return false
                }
                column.setLaunch(directory: task.cwd, environment: environment)
                return true
            }) { [self] remaining in
                guard remaining.isEmpty else {
                    finish("The previous worker still has running processes (\(remaining.joined(separator: ", "))). Retry after they exit.", true)
                    return false
                }
                guard stillAllowed(), !task.isClosing, !task.isInactive, task.profileID == spaceID, workspaces.contains(where: { $0 === task }),
                      task.columns.contains(where: { $0 === column && !$0.isClosing }), Self.existingDirectory(task.cwd) != nil,
                      MissionEventCenter.shared.drain()
                else {
                    finish("The task closed or Nirux couldn’t record the worker’s Mission. The replacement did not launch.", true)
                    return false
                }
                // The ledger holds no Antigravity conversation.
                if let session, choice.agent != .agy {
                    let record = choice.agent == .codex ? sessionLedger.codexSession(session, in: task.id)
                        : sessionLedger.session(agent: choice.agent, sessionID: session)
                    guard record?.workspaceID == task.id, record?.agentUUID == uuid else {
                        finish("The conversation no longer belongs to this worker.", true)
                        return false
                    }
                }
                // A quit during launch must restore the stopped terminal, never its previous worker.
                saveState()
                guard store.resumeWorker(workspaceID: id, agentUUID: uuid, missionID: task.missionID, as: choice.agent) else {
                    finish("Nirux couldn’t save the new Mission route. Retry the switch.", true)
                    return false
                }
                let now = Date().timeIntervalSince1970
                column.noteTurn = prompt.flatMap { words in openingSource.map { .init(words, context: $0, at: now, delivery: .launch) } }
                sessionLedger.closeSessions(ofWorker: uuid, at: now)
                DispatchQueue.main.async {
                    self.confirmTaskLaunch(choice, in: task, column: column, deadline: .now() + 12, answer: finish)
                }
                return true
            }
        }
    }

    /// Why a task's worker can't switch to `choice`: a read-only task's CLI
    /// needs a read-only mode; it runs that CLI already, unless it waits for
    /// its resume or starts afresh.
    static func taskSwitchRefusal(current: CodingAgent?, choice: CodingAgent, awaitingResume: Bool, freshStart: Bool, readOnly: Bool = false) -> String? {
        if readOnly, !readOnlyAgents.contains(choice) { return "This task only reads, and \(choice.rawValue) has no read-only mode. Choose another CLI." }
        guard current == choice, !awaitingResume, !freshStart else { return nil }
        return "This task already runs \(choice.rawValue). Choose another CLI."
    }

    /// The latest conversation `agentUUID` had in `workspace`.
    func previousSession(of workspace: WorkspaceState, agentUUID: String, agent: CodingAgent? = nil) -> AgentSessionRecord? {
        profiles.flatMap { sessionLedger.sessions(inSpace: $0.id) }
            .filter { $0.workspaceID == workspace.id && $0.agentUUID == agentUUID && (agent == nil || $0.agent == agent) }.max { $0.lastActivityAt < $1.lastActivityAt }
    }

    private func confirmTaskLaunch(
        _ choice: TaskAgentChoice, in task: WorkspaceState, column: ColumnState, deadline: DispatchTime, answer: @escaping LeadAnswer
    ) {
        guard !task.isClosing, workspaces.contains(where: { $0 === task }), task.columns.contains(where: { $0 === column && !$0.isClosing })
        else { return answer("The task’s terminal closed during the switch.", true) }
        let snapshot = ProcessSnapshot()
        if column.runningOrDeferredAgent(snapshot: snapshot) == choice.agent {
            saveState(snapshot: snapshot)
            updateSidebar()
            return answer("Resumed “\(task.title)” with \(choice.agent.rawValue)\(choice.model.map { " (\($0))" } ?? "").", false)
        }
        guard column.pty?.hasExited != true, DispatchTime.now() < deadline else {
            return answer("Nirux couldn’t confirm \(choice.agent.rawValue) started. Check the task’s terminal, then retry the switch.", true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.confirmTaskLaunch(choice, in: task, column: column, deadline: deadline, answer: answer)
        }
    }
}

extension TaskResumeHandover {
    /// Secrets go before each text is cut: half a token looks like none.
    @MainActor static func prompt(
        task: WorkspaceState, previous: AgentSessionRecord?, agent: CodingAgent, missions: [Mission], thread: [String], opening: String? = nil
    ) -> String {
        var lines = opening == nil
            ? ["Continue the existing Nirux task “\(MissionAnswerContext.clipped(withholdingSecrets(task.title), 160))” in this checkout. Preserve work in progress."] : []
        lines += thread
        for (label, value) in [("Goal", task.purpose), ("Last update", task.lastSummary), ("Next step", task.nextStep), ("Blocker", task.blocker)] {
            if let value, let text = AgentText.clean(withholdingSecrets(value), maxLength: 600) { lines.append("\(label): \(text)") }
        }
        if let pr = task.prInfo { lines.append("Pull request #\(pr.number)") }
        if let previous { lines.append("Previous conversation in Session History: \(previous.agent.rawValue) \(previous.sessionID).") }
        if let mission = missions.first(where: { $0.id == task.missionID }) {
            if let answers = MissionAnswerContext.text(for: mission, among: missions, shown: withholdingSecrets) { lines.append(answers) }
            for event in mission.events.filter({ ($0.kind == .instruction && $0.childConsumedAt != nil) || $0.kind == .completed }).suffix(3) {
                lines.append("\(event.kind == .completed ? "Last result" : "Parent instruction"): \(MissionAnswerContext.clipped(withholdingSecrets(event.message), 400))")
            }
            lines.append(agent == .claude ? NiruxShellView.typedAnswerMission : NiruxShellView.waitingMission)
        }
        if task.nextStep == nil, opening == nil {
            lines.append("Check the current changes and the latest instructions before continuing. Ask about any missing decision.")
        }
        // The wake's own words go back to the agent they were left for.
        return ((opening.map { [$0] } ?? []) + lines.map(withholdingSecrets)).joined(separator: "\n")
    }
}
