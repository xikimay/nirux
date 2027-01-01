import AppKit

// MARK: - A task's tools (TaskTools)

/// What the app does for the tools of a task's agent: any workspace's
/// column but a Lead's (NiruxShellView+LeadTools hands the request over).
/// It acts on the sub-tasks that agent started only: it starts them under
/// its task, lists them, answers their questions. Two levels: a sub-task
/// has none of its own. It also queues its own pull request
/// (NiruxShellView+TaskQueue). The space tools act as the Lead's, where the
/// task's space lets its tasks manage spaces. Never in a workspace opened
/// from outside Nirux.
extension NiruxShellView {
    func handleTaskRequest(_ request: LeadChannel.Request, from caller: WorkspaceState, answer: @escaping LeadAnswer) {
        let arguments = request.argumentObject
        if ResidentTools.names.contains(request.tool) {
            if let problem = ResidentTools.argumentProblem(request.tool, arguments) { return answer(problem, true) }
            let snapshot = ProcessSnapshot()
            let column = caller.columns.first { $0.agentUUID == request.agentUUID }
            let foreground = column?.pty?.foregroundProcess(snapshot: snapshot)
            let cli = foreground?.interactiveAgent?.wakeCLI
            let thread: String? = switch cli {
            case .codex: sessionLedger.codexSession(request.callerThreadID, in: caller.id)?.sessionID
            // It goes into a command line and a path.
            case .agy: [request.callerThreadID, column.flatMap { conversation(of: $0, foreground: foreground) }]
                .compactMap(\.self).first { AgyRoleHook.reached($0, ofTask: caller.id) }
            case .claude, nil: nil
            }
            if cli == .codex, thread == nil {
                return answer("Nirux has no record of the calling Codex thread in this task. Finish a turn here before trying again.", true)
            }
            switch request.tool {
            case ResidentTools.wakeMe:
                return noteWake(arguments, from: caller, column: column, foreground: foreground, callerThreadID: thread, answer: answer)
            case ResidentTools.askAgent:
                return askAgent(arguments, from: caller, agentUUID: request.agentUUID, cli: cli, thread: thread, snapshot: snapshot, answer: answer)
            default:
                return answerAgent(arguments, from: caller, agentUUID: request.agentUUID, cli: cli, thread: thread, answer: answer)
            }
        }
        if request.tool == SquadTools.say {
            if let problem = SquadTools.sayProblem(arguments) { return answer(problem, true) }
            guard hooksReadBeforeTyping(), let owner = squadOwner(of: caller, agentUUID: request.agentUUID) else {
                return answer("You are in no squad. Nothing was said.", true)
            }
            guard squadCaller(request, in: owner) else {
                if owner === caller { return answer("Reconnect nirux in this Antigravity terminal. Its conversation didn’t match. Nothing was said.", true) }
                return answer("Resume the conversation that joined the squad, or ask the user to remove and re-add this agent. Nothing was said.", true)
            }
            return say(arguments, from: request.agentUUID, in: owner, answer: answer)
        }
        let managesSpaces = LeadTools.isSpaceCall(request.tool, arguments)
        let notesProduct = ProductTools.taskNames.contains(request.tool)
        let opensSquad = SquadTools.creationNames.contains(request.tool)
        guard TaskTools.names.contains(request.tool) || PlanTools.taskNames.contains(request.tool) || notesProduct || managesSpaces || opensSquad else {
            return answer("Only a space's Lead can use \(request.tool).", true)
        }
        // Its agents act for whoever sent the link, not for the user: no
        // pre-allowed agents, no space environment or setup script.
        guard !caller.startedOutsideNirux else {
            let refused = managesSpaces ? "manage spaces."
                : PlanTools.taskNames.contains(request.tool) ? "write the day plan."
                : notesProduct ? "note on a product task."
                : request.tool == TaskTools.queuePullRequest ? "queue a pull request."
                : "start or follow sub-tasks. The user starts tasks with ⌘N."
            return answer("This workspace was opened by a link from outside Nirux: its agents can't " + refused, true)
        }
        if managesSpaces { return taskSpaceTool(request.tool, arguments, from: caller, answer: answer) }
        if PlanTools.taskNames.contains(request.tool) { return taskSteps(arguments, from: caller, answer: answer) }
        if notesProduct { return taskProductNote(arguments, from: caller, askedIn: request.spaceID, answer: answer) }
        if let problem = LeadTools.problem(tool: request.tool, arguments: arguments, subtask: true) { return answer(problem, true) }
        if request.tool == TaskTools.queuePullRequest {
            guard request.spaceID == nil || request.spaceID == caller.profileID else { return answer("The calling task changed space.", true) }
            return taskQueuePullRequest(from: caller, agentUUID: request.agentUUID, answer: answer)
        }
        if opensSquad {
            guard caller.squad == nil, squadOwner(of: caller, agentUUID: request.agentUUID) == nil else { return answer("You are in a squad already: tell the user which agent it misses, they add it.", true) }
            guard let space = profiles.first(where: { $0.id == caller.profileID }), hasTeam(inSpace: space.id) else {
                return answer("This space has its team off: the user starts a squad with New Squad….", true)
            }
            guard !isSubtask(caller) else {
                return answer("This is a sub-task: it can't open a squad. Tell the agent that started it what else is needed.", true)
            }
            if request.tool == SquadTools.listAgents { return answer(squadAgentList(inSpace: space.id), false) }
            guard openSquads(askedBy: caller) + pendingSquadStarts[caller.id, default: 0] < SquadTools.maxPerTask else {
                return answer("This task already opened \(SquadTools.maxPerTask) squads, the most it may: ask the user to close one.", true)
            }
            return createSquad(arguments, in: space, parent: .init(workspaceID: caller.id, agentUUID: request.agentUUID),
                               call: .toStart(at: request.createdAt, by: caller.id),
                               answer: countingStart(of: caller.id, in: \.pendingSquadStarts, until: answer))
        }
        let subtasks = subtasks(of: caller)
        let place = subtaskPlace(of: caller)
        if let refusal = subtaskRefusal(for: caller, place: place, subtasks: subtasks) { return answer(refusal, true) }
        let parent = NewTask.MissionParent(workspaceID: caller.id, agentUUID: request.agentUUID)
        switch request.tool {
        case LeadTools.startTask:
            if request.spaceID != nil && request.spaceID != caller.profileID { return answer("The calling task changed space.", true) }
            if arguments["after"] != nil { return answer("Only the space’s Lead can start a waiting task.", true) }
            let answer = withRecentStarts(for: caller, agentUUID: request.agentUUID, answer)
            selectTaskAgent(arguments, parent: parent, spaceID: caller.profileID, answer: answer) { selection in
                self.taskStartSubtask(arguments, selection: selection, from: caller, place: self.subtaskPlace(of: caller),
                                      subtasks: self.subtasks(of: caller), parent: parent,
                                      call: .toStart(at: request.createdAt, by: caller.id), answer: answer)
            }
        case LeadTools.listTasks:
            answer(taskSubtaskList(of: caller, for: parent, subtasks: subtasks), false)
        case LeadTools.tell, LeadTools.askUser:
            let name = LeadTools.string(arguments, "task") ?? ""
            guard let (subtask, mission) = taskSubtask(name, for: parent, among: subtasks) else {
                return answer("No sub-task of yours is named “\(name)”, or several share that name: use its branch or title "
                    + "from list_tasks (its folder, for a sub-task without a repository).", true)
            }
            if request.tool == LeadTools.tell {
                sendInstruction(LeadTools.string(arguments, "message") ?? "", to: subtask, in: mission, answer: answer)
            } else {
                handQuestionToUser(of: subtask, in: mission, because: LeadTools.string(arguments, "why") ?? "", answer: answer)
            }
        case LeadTools.reply:
            taskReply(arguments, for: parent, answer: answer)
        default:
            answer("Unknown tool: \(request.tool)", true)
        }
    }

    /// The open sub-tasks of `task`, in the sidebar's order.
    func subtasks(of task: WorkspaceState) -> [WorkspaceState] {
        workspaceStore.visibleWorkspaceIndices(in: task.profileID).map { workspaces[$0] }
            .filter { $0.parentWorkspaceID == task.id && !$0.isClosing }
    }

    /// The sub-tasks (of `subtasks`, `task`'s) that count against
    /// `TaskTools.maxRunningSubtasks`: not archived, their latest Mission
    /// from `task` still active. One the user started under it, or that
    /// reports to someone else, never completes for it, and doesn't count.
    func runningSubtaskCount(of task: WorkspaceState, among subtasks: [WorkspaceState]? = nil) -> Int {
        _ = MissionStore.shared.ensureLoaded()
        let missions = MissionStore.shared.missions.filter { $0.parentWorkspaceID == task.id }
        return (subtasks ?? self.subtasks(of: task)).filter { subtask in
            guard !subtask.isInactive else { return false }
            let mission = missions.filter { $0.childWorkspaceID == subtask.id }.max { $0.createdAt < $1.createdAt }
            return mission?.status == .active
        }.count
    }

    /// A sub-task: its parent, a task, is still open. A Lead's tasks are
    /// the space's own list, and a plain workspace has no sub-tasks.
    func isSubtask(_ workspace: WorkspaceState) -> Bool {
        guard let parentID = workspace.parentWorkspaceID,
              let parent = workspaces.first(where: { $0.id == parentID && !$0.isClosing })
        else { return false }
        return Self.isTask(parent)
    }

    /// Why `caller` can't have sub-tasks; nil when it can (a task, or one
    /// that still has some, its folder gone). `place`: `subtaskPlace(of:)`.
    func subtaskRefusal(
        for caller: WorkspaceState, place: NewTaskPanel.ParentTask.Place?, subtasks: [WorkspaceState]
    ) -> String? {
        if isSubtask(caller) {
            return "This is a sub-task: it can't have sub-tasks of its own (two levels at most). Do the work here, "
                + "or tell the agent that started it what else is needed."
        }
        guard place != nil || !subtasks.isEmpty else {
            return "This workspace isn't a task (a worktree of one of its space's repositories, or a task's folder), "
                + "so it has no sub-tasks: to start a task from here, use the nirux-worktree skill."
        }
        return nil
    }

    /// As the Lead's, while the task's space lets its tasks manage spaces:
    /// the agent may have listed the tools before the user turned it off,
    /// or before the task moved.
    private func taskSpaceTool(_ tool: String, _ arguments: [String: Any], from caller: WorkspaceState, answer: @escaping LeadAnswer) {
        guard let space = profiles.first(where: { $0.id == caller.profileID }) else { return answer("This task's space is gone.", true) }
        guard tasksManageSpaces(inSpace: space.id) else {
            return answer("“\(MissionPromptText.quoted(space.name))” doesn't let its tasks manage spaces: the user can turn on "
                + "“Tasks can manage spaces” in its Space Settings › Defaults.", true)
        }
        if let problem = LeadTools.problem(tool: tool, arguments: arguments) { return answer(problem, true) }
        handleSpaceTool(tool, arguments, caller: spaceToolCaller(caller), in: space, answer: answer)
    }

    // MARK: start_task

    /// `answer`, a start of `callerID`'s counted until it: by then its
    /// workspace exists, or nothing was made.
    private func countingStart(
        of callerID: String, in starts: ReferenceWritableKeyPath<NiruxShellView, [String: Int]>, until answer: @escaping LeadAnswer
    ) -> LeadAnswer {
        self[keyPath: starts][callerID, default: 0] += 1
        return { [weak self] text, isError in
            if let self, let pending = self[keyPath: starts][callerID] {
                self[keyPath: starts][callerID] = pending > 1 ? pending - 1 : nil
            }
            answer(text, isError)
        }
    }

    private func taskStartSubtask(
        _ arguments: [String: Any], selection: TaskAgentSelection, from caller: WorkspaceState, place: NewTaskPanel.ParentTask.Place?,
        subtasks: [WorkspaceState], parent: NewTask.MissionParent, call: Agreement.Call, answer: @escaping LeadAnswer
    ) {
        guard !caller.isClosing, !isSubtask(caller), let place, let space = profiles.first(where: { $0.id == caller.profileID }) else {
            return answer("Nirux can't start a sub-task here any more: this task's folder or repository isn't there.", true)
        }
        let running = runningSubtaskCount(of: caller, among: subtasks) + pendingSubtaskStarts[caller.id, default: 0]
        guard running < TaskTools.maxRunningSubtasks else {
            return answer("This task already runs \(running) sub-tasks, the most it may: wait until one completes, "
                + "or ask the user to archive one.", true)
        }
        let description = LeadTools.string(arguments, "description") ?? ""
        let templateName = LeadTools.string(arguments, "template")
        let options = LeadTools.startOptions(arguments)
        guard leadStartsTasksWithoutAsking(spaceID: space.id) else {
            return taskProposeSubtask(
                description, options: options, templateName: templateName, selection: arguments["agent"] != nil || selection.model != nil ? selection : nil,
                under: caller, parent: parent, answer: answer
            )
        }
        let folder: NewTask.Place?
        let repository: NewTaskPanel.Repository?
        switch place {
        case .folder(let path):
            folder = .folder(parent: path, name: NewTask.suggestedFolderName(description: options.title ?? description), makesParent: false)
            repository = nil
        case .repository(let key):
            folder = nil
            repository = newTaskRepositories(of: space).first { $0.key == key }
            guard repository != nil else {
                return answer("Nirux can't tell which repository this task works in: ask the user to start the sub-task with ⌘N.", true)
            }
        }
        let callerID = caller.id
        let answer = countingStart(of: callerID, in: \.pendingSubtaskStarts, until: answer)
        Self.readNewTaskInfo(
            spaceID: space.id, folder: repository?.folder, anchors: space.anchors, stateDirectory: Persistence.stateDirectory
        ) { [weak self] info in
            guard let self else { return answer("Nirux is closing: nothing was started.", true) }
            // It lists under the task, reports to its agent with Missions
            // off, and opens behind what the user is doing.
            self.startAgentTask(
                description, options: options, templateName: templateName, info: info, selection: selection, spaceID: space.id, parent: parent,
                folder: folder, repository: repository, configure: { request in
                    request.parentWorkspaceID = callerID
                    request.reportsToTask = true
                    request.startedByTaskAgent = true
                    request.askedBy = parent
                    request.call = call
                }, answer: answer
            )
        }
    }

    /// "Starts tasks without asking" off: the New Sub-task sheet under the
    /// task, filled in, now or once the sheet up closes (as a Lead's
    /// proposal waits); the sub-task reports to the agent if the user
    /// starts it as a sub-task, and the agent hears what the user did.
    private func taskProposeSubtask(
        _ description: String, options: NewTask.StartOptions, templateName: String?, selection: TaskAgentSelection?, under caller: WorkspaceState, parent: NewTask.MissionParent,
        answer: @escaping LeadAnswer
    ) {
        let proposal = LeadProposal(
            spaceID: caller.profileID, repository: .spaceDefault, description: description, options: options, templateName: templateName,
            parent: parent, subtaskOf: caller.id, selection: selection
        )
        let followUp = "If they start it under your task, it reports to you; either way, a line tells you what they did."
        if pendingLeadProposals.isEmpty, showLeadProposal(proposal) {
            return answer("Proposed to the user in the New Sub-task sheet (the space’s setting “Starts tasks without asking” is off). "
                + followUp, false)
        }
        pendingLeadProposals.append(proposal)
        scheduleLeadProposals()
        let ahead = pendingLeadProposals.count - 1
        answer("Queued for the user: the New Sub-task sheet shows it once "
            + "\(ahead == 0 ? "the sheet open now closes" : "\(ahead) proposal(s) ahead are done"). " + followUp, false)
    }

    /// A line for the agent that proposed a sub-task (`parent`), handed to
    /// its waiter hook or typed once its prompt is free, as a Lead's notices are.
    func tellProposer(_ parent: NewTask.MissionParent, _ text: String, forSessionID: String? = nil) {
        pendingLeadNotices.append(LeadNotice(
            workspaceID: parent.workspaceID, agentUUID: parent.agentUUID,
            text: "\(MissionPromptText.prefix) \(text)", queuedAt: Date().timeIntervalSince1970, forSessionID: forSessionID
        ))
        typeLeadNotices()
    }

    // MARK: list_tasks

    /// The task's sub-tasks, as the Lead's list gives its tasks; the
    /// questions and results of those `parent` (this agent) started.
    func taskSubtaskList(of caller: WorkspaceState, for parent: NewTask.MissionParent, subtasks: [WorkspaceState]) -> String {
        guard let space = profiles.first(where: { $0.id == caller.profileID }) else { return "This task's space is gone." }
        let snapshot = ProcessSnapshot()
        let store = MissionStore.shared
        _ = store.ensureLoaded()
        var lines: [String] = []
        for subtask in subtasks {
            var line = taskListHead(subtask, in: space, parentTitle: nil, snapshot: snapshot)
            let mission = store.missions.filter { $0.childWorkspaceID == subtask.id && $0.parentWorkspaceID == caller.id }
                .max { $0.createdAt < $1.createdAt }
            if let mission, mission.parentAgentUUID == parent.agentUUID {
                line += taskListMissionLine(mission, of: subtask, store: store)
            } else {
                line += mission == nil ? " · doesn't report to you (the user started it)" : " · reports to another agent of this task"
            }
            line += taskListBudgetLine(subtask) + taskListStatusLine(subtask)
            lines.append(line)
        }
        let running = runningSubtaskCount(of: caller, among: subtasks)
        let title = MissionPromptText.quoted(caller.title)
        let header = subtasks.isEmpty
            ? "“\(title)” has no sub-task."
            : "“\(title)”: \(subtasks.count == 1 ? "1 sub-task" : "\(subtasks.count) sub-tasks"), "
                + "\(running) running of \(TaskTools.maxRunningSubtasks) at most."
        return ([header] + lines).joined(separator: "\n")
    }

    // MARK: tell, reply, ask_user

    /// The sub-task named `name` that `parent` (this agent) started, and its
    /// latest Mission from it: one the user started, or another agent of
    /// the task, isn't its to tell.
    private func taskSubtask(
        _ name: String, for parent: NewTask.MissionParent, among subtasks: [WorkspaceState]
    ) -> (workspace: WorkspaceState, mission: Mission)? {
        _ = MissionStore.shared.ensureLoaded()
        let missions = MissionStore.shared.missions.filter { $0.parentWorkspaceID == parent.workspaceID }
        return namedTask(name, among: subtasks) { subtask in
            missions.filter { $0.childWorkspaceID == subtask.id }.max { $0.createdAt < $1.createdAt }
                .flatMap { $0.parentAgentUUID == parent.agentUUID ? $0 : nil }
        }
    }

    private func taskReply(_ arguments: [String: Any], for parent: NewTask.MissionParent, answer: @escaping LeadAnswer) {
        let questionID = LeadTools.string(arguments, "question") ?? ""
        let store = MissionStore.shared
        _ = store.ensureLoaded()
        // Typed into this agent's prompt: another column's isn't its to answer.
        guard let mission = store.missions.first(where: { mission in
            mission.parentWorkspaceID == parent.workspaceID && mission.parentAgentUUID == parent.agentUUID
                && mission.events.contains { $0.id == questionID && $0.kind == .question }
        }) else {
            return answer("No question “\(questionID)” from one of your sub-tasks: copy its id from the [Nirux Mission] message "
                + "or list_tasks.", true)
        }
        sendReply(arguments, to: questionID, in: mission, answer: answer)
    }
}
