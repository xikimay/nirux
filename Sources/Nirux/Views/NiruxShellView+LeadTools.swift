import AppKit

// MARK: - The Lead's tools (docs/design/spaces.md, "The Lead")

/// What the app does for each of the Lead's tools (see LeadTools), sent by
/// the MCP server through LeadChannel. A request is checked against the
/// app's own state first: it must come from a column of a space's Lead,
/// and it acts in that space only. One from another workspace's column
/// goes to that task's tools (NiruxShellView+TaskTools).
extension NiruxShellView {
    typealias LeadAnswer = @MainActor (_ text: String, _ isError: Bool) -> Void

    func handleLeadRequest(_ request: LeadChannel.Request, answer: @escaping LeadAnswer) {
        if request.tool == CIStatusTool.name { return noteChecksAsk(request, answer: answer) }
        if request.tool == KeepFactTool.name { return keepFact(request, answer: answer) }
        if request.tool == SetupTool.name { return readSetup(request, answer: answer) }
        if request.tool == ChangeSetupTool.name { return changeSetup(request, answer: answer) }
        if SquadTools.names.contains(request.tool) {
            guard let task = workspaces.first(where: { $0.id == request.workspaceID }), !task.isInactive, !task.isClosing,
                  task.columns.contains(where: { $0.agentUUID == request.agentUUID && !$0.isClosing }),
                  request.spaceID == nil || request.spaceID == task.profileID else {
                return answer("The calling terminal is no longer active in this space.", true)
            }
        }
        if let caller = workspaces.first(where: { $0.id == request.workspaceID && !$0.isLead && !$0.isClosing }),
           caller.columns.contains(where: { $0.agentUUID == request.agentUUID }) {
            return handleTaskRequest(request, from: caller, answer: answer)
        }
        guard let lead = workspaces.first(where: { $0.id == request.workspaceID && $0.isLead && !$0.isClosing }),
              lead.columns.contains(where: { $0.agentUUID == request.agentUUID }),
              let space = profiles.first(where: { $0.id == lead.profileID })
        else {
            return answer("Only a space's Lead can use this tool: this terminal isn't one, or its Lead was turned off.", true)
        }
        let arguments = request.argumentObject
        if ProductTools.names.contains(request.tool) || (request.tool == LeadTools.startTask && arguments["product"] != nil) {
            guard request.spaceID == space.id else { return answer("This Product request belongs to another space.", true) }
        }
        if PlanTools.leadNames.contains(request.tool) { return leadPlanTool(request.tool, arguments, in: space, answer: answer) }
        if ProductTools.names.contains(request.tool) { return leadProductTool(request.tool, arguments, in: space, answer: answer) }
        if let problem = LeadTools.problem(tool: request.tool, arguments: arguments) { return answer(problem, true) }
        if LeadTools.isSpaceCall(request.tool, arguments) {
            return handleSpaceTool(request.tool, arguments, caller: spaceToolCaller(lead), in: space, answer: answer)
        }
        let parent = NewTask.MissionParent(workspaceID: lead.id, agentUUID: request.agentUUID)
        let start = Agreement.Call.toStart(at: request.createdAt, by: lead.id)
        switch request.tool {
        case LeadTools.startTask:
            let answer = withRecentStarts(for: lead, agentUUID: request.agentUUID, answer)
            selectTaskAgent(arguments, parent: parent, spaceID: space.id, answer: answer) { selection in
                self.startProductIfRequested(arguments, in: space.id, answer: answer) { product, reply in
                    self.leadStartTask(arguments, selection: selection, in: space, parent: parent, call: start, product: product, answer: reply)
                }
            }
        case SquadTools.listAgents: answer(squadAgentList(inSpace: space.id), false)
        case SquadTools.createSquad: createSquad(arguments, in: space, parent: parent, call: start, answer: answer)
        case LeadTools.setTaskAfter: changeWaitingTask(arguments, in: space, call: start, answer: answer)
        case LeadTools.listTasks: answer(leadTaskList(in: space, lead: lead.id), false)
        case LeadTools.tell: leadTell(arguments, in: space, lead: parent, answer: answer)
        case LeadTools.withdrawTell: leadWithdrawTell(arguments, in: space, leadID: lead.id, answer: answer)
        case LeadTools.reply: leadReply(arguments, in: space, lead: lead.id, answer: answer)
        case LeadTools.askUser: leadAskUser(arguments, in: space, lead: lead.id, answer: answer)
        case LeadTools.mergeQueueStatus, LeadTools.stopMergeQueue:
            inspectOrStopLeadQueue(arguments, in: space, parent: parent, stop: request.tool == LeadTools.stopMergeQueue, answer: answer)
        case LeadTools.queueMerge: leadQueueMerge(arguments, in: space, parent: parent, answer: answer)
        case LeadTools.setTaskContext: leadSetTaskContext(arguments, in: space, lead: lead.id, answer: answer)
        case LeadTools.proposeRule: leadProposeRule(arguments, in: space, parent: parent, answer: answer)
        case LeadTools.proposeBrick: leadProposeBrick(arguments, in: space, parent: parent, answer: answer)
        case LeadTools.closeTask: leadCloseTask(arguments, in: space, calledAt: request.createdAt, answer: answer)
        case LeadTools.moveTask: leadMoveTask(arguments, in: space, answer: answer)
        case LeadTools.renameTask: leadRenameTask(arguments, in: space, answer: answer)
        case LeadTools.setTaskParent: leadSetTaskParent(arguments, in: space, answer: answer)
        case LeadTools.readThread: leadReadThread(arguments, in: space, answer: answer)
        case LeadTools.readTask: leadReadTask(arguments, in: space, answer: answer)
        case LeadTools.resumeTask:
            let name = LeadTools.string(arguments, "task") ?? ""
            guard let task = leadTask(name, in: space, lead: lead.id) else { return answer(noLeadTask(name), true) }
            switch TaskAgentChoice.parse(arguments) {
            case .success(let choice): resumeTask(task.workspace, with: choice, answer: answer)
            case .failure(let problem): answer(problem.localizedDescription, true)
            }
        case LeadTools.interruptTask: leadInterruptTask(arguments, in: space, lead: lead.id, answer: answer)
        case LeadTools.recordReview: leadRecordReview(arguments, in: space, lead: lead.id, answer: answer)
        case LeadTools.dailyPass: leadDailyPass(in: space, lead: lead, answer: answer)
        default: answer("Unknown tool: \(request.tool)", true)
        }
    }

    // MARK: start_task

    func selectTaskAgent(
        _ arguments: [String: Any], parent: NewTask.MissionParent, spaceID: String, answer: @escaping LeadAnswer,
        then start: @escaping @MainActor (TaskAgentSelection) -> Void
    ) {
        let model = LeadTools.string(arguments, "model")
        let explicitAgent = LeadTools.string(arguments, "agent").flatMap(CodingAgent.init(launchable:))
        let fallback = defaultTaskSelection(forSpace: spaceID)
        // A model named alone is one of the space's own agent's.
        let selection: TaskAgentSelection
        if explicitAgent == nil, model == nil {
            selection = fallback
        } else {
            let agent = explicitAgent ?? SpaceDefaultsStore.defaults(forSpace: spaceID).taskAgent
            selection = TaskAgentSelection(agent: agent, model: model)
        }
        if LeadTools.string(arguments, "effort") != nil, let refusal = AgentEffort.refusal(for: selection.agent) { return answer(refusal, true) }
        guard arguments["agent"] != nil || selection.model != nil else { return start(selection) }
        let validate = sideEffects.validateTaskAgent
        let environment = SpaceDefaultsStore.defaults(forSpace: spaceID).effectiveEnvironment
        Task { @MainActor in
            do {
                let validated = try await Task.detached { try validate(selection, environment) }.value
                guard let caller = requestingTerminal(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID),
                      caller.workspace.profileID == spaceID else {
                    return answer("The requesting terminal closed or changed spaces while Nirux checked the model.", true)
                }
                start(validated)
            } catch {
                answer(error.localizedDescription, true)
            }
        }
    }

    func leadStartTask(
        _ arguments: [String: Any], selection: TaskAgentSelection, in space: WorkspaceProfile, parent: NewTask.MissionParent,
        call: Agreement.Call, product: ProductRegister.Start? = nil, answer: @escaping LeadAnswer
    ) {
        let description = LeadTools.string(arguments, "description") ?? ""
        let planLine = LeadTools.string(arguments, "plan_line")
        if let planLine, let problem = plannedSessionProblem(planLine, inSpace: space.id) { return answer(problem, true) }
        let isPlanned = planLine != nil || product != nil
        let call = isPlanned ? call.fromAPlan : call
        let repositories = newTaskRepositories(of: space)
        let repository: NewTaskPanel.Repository?
        var asksNoRepository = false
        if let name = LeadTools.string(arguments, "repo") {
            // A bare repository has no checkout to start in.
            let named = space.anchors.filter { $0.folder != nil }.named(name)
            if named.count > 1 { return answer(LeadTools.ambiguousRepo(name, named), true) }
            if let match = repositories.first(where: { $0.key == named.first?.key }) {
                repository = match
            } else if name.caseInsensitiveCompare(LeadTools.noRepository) == .orderedSame {
                repository = nil
                asksNoRepository = true
            } else {
                let names = (repositories.map(\.name) + ["\"\(LeadTools.noRepository)\" (a new folder, no repository)"])
                return answer("No repository named “\(name)” in \(space.name): \(names.joined(separator: ", ")).", true)
            }
        } else {
            // A space without a repository starts its tasks in folders.
            let preferred = space.anchors.defaultAnchor.map(space.anchors.canonical)
            repository = repositories.first { $0.key == preferred?.key } ?? repositories.first
        }
        let templateName = LeadTools.string(arguments, "template")
        let options = LeadTools.startOptions(arguments, productStart: product)
        let after = LeadTools.string(arguments, "after")
        guard leadStartsTasksWithoutAsking(spaceID: space.id) else {
            if after != nil { return answer("Waiting tasks require Starts tasks without asking in Space Settings.", true) }
            return leadProposeTask(
                description, options: options, selection: arguments["agent"] != nil || selection.model != nil ? selection : nil,
                repository: repository, withoutRepository: asksNoRepository, templateName: templateName,
                planLine: planLine, in: space, parent: parent, answer: answer
            )
        }
        // A queued start needs only the template and anchor. A folder anchor must still be checked for a repository.
        let folderToRead = after != nil && repository?.isFolder == false ? nil : repository?.folder
        Self.readNewTaskInfo(
            spaceID: space.id, folder: folderToRead, anchors: space.anchors, stateDirectory: Persistence.stateDirectory
        ) { [weak self] info in
            guard let self else { return }
            if let after {
                guard self.leadWorkspace(inSpace: space.id)?.id == parent.workspaceID else {
                    return answer("The space’s Lead changed before the task could be queued.", true)
                }
                guard let repository, !repository.isFolder || info.target != nil else { return answer("A waiting task needs a repository.", true) }
                let template = info.templates.first { $0.name.caseInsensitiveCompare(templateName ?? "") == .orderedSame }
                if let templateName, template == nil { return answer("No template named “\(templateName)”.", true) }
                let pending = MergeWait.PendingStart(description: description, repositoryKey: repository.key,
                                                     repository: repository.name, template: template,
                                                     selection: arguments["agent"] != nil || selection.model != nil ? selection : nil, options: options,
                                                     isPlanned: isPlanned)
                return self.queueWaitingTask(pending, after: after, planLine: planLine, in: space, call: call, answer: answer)
            }
            let folder = newTaskFolder(named: options.title ?? description, in: repository, info: info)
            // It opens behind what the user is doing.
            self.startAgentTask(
                description, options: options, templateName: templateName, info: info, selection: selection, spaceID: space.id, parent: parent,
                folder: folder, repository: repository, configure: { request in
                    let isLead = self.workspaces.contains { $0.id == parent.workspaceID && $0.isLead }
                    request.startedByLead = isLead
                    request.startedByTaskAgent = !isLead
                    request.askedBy = parent
                    request.call = call
                    request.planLine = planLine
                    // The user follows a squad in its thread.
                    if options.squad != nil { request.reportsTo = nil }
                }, answer: answer
            )
        }
    }

    /// No repository, or a folder of the space surely outside git: a folder
    /// of its own, as ⌘N makes. Nil for a repository.
    func newTaskFolder(
        named name: String, in repository: NewTaskPanel.Repository?, info: NewTaskPanel.ProjectInfo
    ) -> NewTask.Place? {
        if let repository, info.target != nil || !repository.isFolder || !info.isOutsideGit { return nil }
        let tasksFolder = tasksFolder()
        return .folder(
            parent: repository?.folder ?? tasksFolder.path, name: NewTask.suggestedFolderName(description: name),
            makesParent: repository == nil && tasksFolder.isDefault
        )
    }

    /// What a Lead's start_task, a task's and a paired iPhone's do once the space's templates
    /// and the repository's info are read: the template asked for, then the
    /// task in `folder`, or on a new branch of `repository`: the branch
    /// `options` gives, else one made from its title or the description.
    /// `configure` marks the request as the caller's.
    // The request's fields, as start_task gathered them.
    // swiftlint:disable:next function_parameter_count
    func startAgentTask(
        _ description: String, options: NewTask.StartOptions, templateName: String?, info: NewTaskPanel.ProjectInfo, selection: TaskAgentSelection,
        spaceID: String, parent: NewTask.MissionParent?, folder: NewTask.Place?, repository: NewTaskPanel.Repository?,
        configure: @escaping @MainActor @Sendable (inout NewTask.Request) -> Void, answer: @escaping LeadAnswer
    ) {
        if let templateName, !info.templates.contains(where: { $0.name.caseInsensitiveCompare(templateName) == .orderedSame }) {
            let names = info.templates.map(\.name)
            return answer("No template named “\(templateName)”" + (names.isEmpty ? "." : ": \(names.joined(separator: ", ")).") , true)
        }
        let template = templateName.flatMap { name in info.templates.first { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        if let folder {
            var request = NewTask.Request(
                description: description, template: template, agent: selection.agent, model: selection.model, projectID: spaceID,
                place: folder, fetchesFirst: false, reportsTo: parent
            )
            request.productStart = options.productStart
            request.title = options.title
            request.goal = options.goal
            request.effort = options.effort
            request.squad = options.squad
            request.quotaPinned = options.quotaPinned == true
            configure(&request)
            return startLeadTask(request, repository: nil, fetchError: nil, answer: answer)
        }
        guard let repository, let target = info.target else {
            return answer("\(repository?.name ?? "This repository") isn’t a git repository Nirux can start a task in.", true)
        }
        let suggested = options.branch
            ?? NewTask.suggestedBranch(description: description, title: options.title, templateName: template?.name)
        guard !suggested.isEmpty else {
            return answer("No branch name comes out of that description: give a title, or a branch.", true)
        }
        Self.unusedBranch(suggested, repository: target.repository) { [weak self] branch in
            guard let self else { return }
            var request = NewTask.Request(
                description: description, template: template, agent: selection.agent, model: selection.model, projectID: spaceID,
                place: .worktree(target, branch: branch), fetchesFirst: true, reportsTo: parent
            )
            request.suggestedBranch = suggested
            request.productStart = options.productStart
            request.title = options.title
            request.goal = options.goal
            request.effort = options.effort
            request.squad = options.squad
            request.quotaPinned = options.quotaPinned == true
            configure(&request)
            self.startLeadTask(request, repository: repository.name, fetchError: nil, answer: answer)
        }
    }

    /// Starts the task; a failed fetch starts it again from origin's base as
    /// last fetched, once, as ⌘N's "Start Without Fetching". Answers once
    /// the workspace and its Mission exist. `repository` is nil for a
    /// folder. A Lead's task, or a task's sub-task (`reportsToTask`).
    func startLeadTask(
        _ request: NewTask.Request, repository: String?, fetchError: String?, answer: @escaping LeadAnswer
    ) {
        startTask(request, completion: { [weak self] outcome in
            switch outcome {
            case .opened:
                // `opened` answers, once the workspace is there.
                break
            case .failed(let message):
                answer("The task didn’t start: \(message)", true)
            case .fetchFailed(let message):
                guard let self, request.fetchesFirst, let target = request.target, target.remoteBranch != nil else {
                    return answer("Couldn’t fetch \(request.target?.remoteBranchName ?? "origin"): \(message) Nothing was created; tell the user.", true)
                }
                var retry = request
                retry.fetchesFirst = false
                if retry.phoneStart != nil, let base = target.remoteBranchName {
                    self.tellOfPhoneStart("Couldn’t fetch \(base): the session starts from it as last fetched. \(message)")
                }
                if retry.squad != nil {
                    self.showToast("Couldn’t fetch \(target.remoteBranchName ?? "origin"): the squad starts from it as last fetched", tone: .error)
                }
                self.startLeadTask(retry, repository: repository, fetchError: message, answer: answer)
            }
        }, opened: { [weak self] workspaceID, created in
            guard let self else { return }
            if request.phoneStart != nil, let problem = created.handoverError { return answer(problem.explanation, true) }
            let label = created.checkedOutBranch ?? created.folderName ?? request.name
            let title = request.workspaceTitle ?? label
            let place: String
            if let repository, let target = request.target {
                let base = target.remoteBranchName
                let from = fetchError.map { "from \(base ?? "origin") as last fetched (the fetch failed: \($0))" }
                    ?? base.map { "from \($0), fetched" } ?? "from the checkout’s HEAD"
                place = "on \(label) in \(repository), \(from)"
            } else {
                place = "in \(created.path), a new folder without a repository"
                    + " (its agent may first ask the user to trust that folder: its row then reads Needs you)"
            }
            if let squad = request.squad {
                return answer("The squad “\(title)” is open \(place): \(squad.map(\.name).joined(separator: ", ")) have started. They talk in "
                    + "its shared thread, which the user opens above Tasks in the sidebar. Tell the user in one line who is in it, and end your turn.", false)
            }
            let reports = MissionStore.shared.missions.contains { mission in
                mission.parentWorkspaceID == request.reportsTo?.workspaceID && mission.childWorkspaceID == workspaceID
            }
            // Why it doesn't: the asking terminal went, or the ledger.
            let requester = request.reportsTo.flatMap { self.requestingTerminal(workspaceID: $0.workspaceID, agentUUID: $0.agentUUID) }
            let alone = request.reportsToTask
                ? (requester == nil ? "your terminal closed meanwhile" : "Nirux couldn’t record its Mission")
                : (requester?.workspace.isLead == true ? "Nirux couldn’t record its Mission" : "your Lead changed meanwhile")
            let warning: String
            if request.agent == .agy, let target = request.target,
               AgyWorktreeTrust.settings(for: created.workingDirectory, home: self.sideEffects.homeDirectory()) == nil {
                warning = " Antigravity may ask the user to trust this worktree (no inherited trust from \(target.repository))."
            } else {
                warning = ""
            }
            let model = request.model.map { ", model \($0)" } ?? ""
            let effort = request.effort.map { ", effort \($0.rawValue)" } ?? ""
            var product = ""
            if let launch = request.productStart {
                let task = try? self.productStore(ofSpace: request.projectID).load().item(launch.task)
                product = task?.sessions.contains(where: { $0.id == workspaceID }) == true
                    ? " Session [\(workspaceID)]." : " Product could not link [\(workspaceID)]. Retry with the same launch key."
            }
            answer("Started “\(title)” \(place), with \(request.agent.rawValue)\(model)\(effort).\(warning)\(product) "
                + (reports ? "It reports to you: its questions and its result come to your prompt."
                    : "It doesn’t report to you (\(alone)): the user follows it."), false)
        })
    }

    /// The first of `branch`, `branch-2`, `branch-3`… no local or remote
    /// branch has (in any case, which the filesystem doesn't tell apart).
    nonisolated static func unusedBranch(
        _ branch: String, repository: String, completion: @escaping @MainActor @Sendable (String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            var candidate = branch
            var suffix = 2
            while GitWorktree.localBranchExistsIgnoringCase(candidate, repoRoot: repository)
                || GitWorktree.existingBranch(candidate, repoRoot: repository).remote, suffix < 100 {
                candidate = "\(branch)-\(suffix)"
                suffix += 1
            }
            let chosen = candidate
            DispatchQueue.main.async { @MainActor in completion(chosen) }
        }
    }

    /// "Starts tasks without asking" off: the New sheet, filled in, in the
    /// Lead's space; the task reports to the Lead if the user starts it.
    /// One sheet at a time: the others wait their turn.
    // The proposal's fields, as start_task gathered them.
    // swiftlint:disable:next function_parameter_count
    func leadProposeTask(
        _ description: String, options: NewTask.StartOptions, selection: TaskAgentSelection?, repository: NewTaskPanel.Repository?,
        withoutRepository: Bool, templateName: String?, planLine: String?,
        in space: WorkspaceProfile, parent: NewTask.MissionParent, answer: @escaping LeadAnswer
    ) {
        let proposal = LeadProposal(
            spaceID: space.id,
            repository: repository.map { .named(key: $0.key) } ?? (withoutRepository ? .noRepository : .spaceDefault),
            description: description, options: options, templateName: templateName, parent: parent, selection: selection,
            planLine: planLine
        )
        let (sheet, followUp) = options.squad == nil
            ? ("New sheet", "If they start it, it reports to you.") : ("New Squad sheet", "End your turn: the user starts it, or not.")
        if pendingLeadProposals.isEmpty, showLeadProposal(proposal) {
            let why = options.squad?.first?.keptID == nil ? "the space’s setting “Starts tasks without asking” is off"
                : "the user must approve these kept agents"
            return answer("Proposed to the user in the \(sheet) (\(why)). \(followUp)", false)
        }
        pendingLeadProposals.append(proposal)
        scheduleLeadProposals()
        let ahead = pendingLeadProposals.count - 1
        answer("Queued for the user: the \(sheet) shows it once \(ahead == 0 ? "the sheet open now closes" : "\(ahead) proposal(s) ahead are done"). "
            + followUp, false)
    }

    /// Shows a proposal when no sheet is up and its Lead is still there; a
    /// task's (`subtaskOf`) under its task, which hears what the user did.
    func showLeadProposal(_ proposal: LeadProposal) -> Bool {
        guard window?.attachedSheet == nil else { return false }
        if let seats = proposal.options.squad {
            showNewSquadSheet(
                shares: proposal.options.title ?? "", brief: proposal.description, seats: seats, spaceID: proposal.spaceID,
                repositoryKey: proposal.repository.key, withoutRepository: proposal.repository == .noRepository, askedBy: proposal.parent
            )
            return true
        }
        if let taskID = proposal.subtaskOf {
            guard let task = workspaces.first(where: { $0.id == taskID && !$0.isClosing }),
                  let panel = showNewSubtaskPanel(under: task)
            else { return false }
            panel.reportsToTaskAgent = proposal.parent
            panel.prefill(proposal, proposedBy: "“\(task.title)”")
            let firstLine = NewTask.workspaceTitle(description: proposal.sheetDescription) ?? proposal.description
            panel.onDeclineProposal = { [weak self] in
                self?.tellProposer(proposal.parent, "The user closed the New Sub-task sheet you proposed (“\(MissionPromptText.quoted(firstLine))”): "
                    + "nothing was started.")
            }
            return true
        }
        guard let panel = showNewPanel(
                  spaceID: proposal.spaceID, selectedKey: proposal.repository.key, withoutRepository: proposal.repository == .noRepository
              )
        else { return false }
        panel.reportsTo = proposal.parent
        panel.prefill(proposal)
        return true
    }

    /// Once a second, while proposals wait: the next one shows when no
    /// sheet is up; one whose Lead went is dropped, or whose task can't
    /// have sub-tasks any more.
    func scheduleLeadProposals() {
        guard leadProposalTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.showNextLeadProposal() }
        }
        RunLoop.main.add(timer, forMode: .common)
        leadProposalTimer = timer
    }

    func showNextLeadProposal() {
        pendingLeadProposals.removeAll { proposal in
            if let taskID = proposal.subtaskOf {
                return !workspaces.contains { $0.id == taskID && !$0.isClosing && offersSubtask($0) }
            }
            return !workspaces.contains {
                $0.id == proposal.parent.workspaceID && ($0.isLead || proposal.options.squad != nil) && !$0.isClosing
            }
        }
        if let next = pendingLeadProposals.first, showLeadProposal(next) { pendingLeadProposals.removeFirst() }
        if pendingLeadProposals.isEmpty {
            leadProposalTimer?.invalidate()
            leadProposalTimer = nil
        }
    }

    // MARK: list_tasks

    /// One paragraph per task of the space, the Lead aside, then its
    /// repositories.
    func leadTaskList(in space: WorkspaceProfile, lead leadID: String) -> String {
        let snapshot = ProcessSnapshot()
        let now = Date().timeIntervalSince1970
        let store = MissionStore.shared
        _ = store.ensureLoaded()
        let tasks = workspaceStore.visibleWorkspaceIndices(in: space.id).map { workspaces[$0] }
            .filter { !$0.isLead && !$0.isClosing }
        let parentTitles = listedParentTitles(in: space.id)
        var lines: [String] = []
        for task in tasks {
            if let wait = task.waitingStart, let state = wait.waitingState {
                lines.append("- “\(MissionPromptText.quoted(task.title))” · \(state.line) · \(wait.pendingStart?.repository ?? "") · \(task.leadTaskReference)"
                    + (task.effort.map { " · effort \($0.rawValue)" } ?? ""))
                continue
            }
            var line = taskListHead(task, in: space, parentTitle: parentTitles[task.id], reference: task.leadTaskReference, snapshot: snapshot)
            // Only what its own tasks sent it: another agent's Mission
            // isn't its to answer, and its tells don't make a task its own.
            let missions = store.missions.filter { $0.childWorkspaceID == task.id && $0.parentWorkspaceID == leadID && $0.oneWay != true }
            if missions.isEmpty {
                line += " · " + Self.notYours(startedByAgent: task.startedByAgent)
            } else if let mission = missions.max(by: { $0.createdAt < $1.createdAt }) {
                line += taskListMissionLine(mission, of: task, store: store)
            }
            for field in WorkspaceState.ContextField.allCases {
                guard let text = Self.leadContextText(task.contextText(field)) else { continue }
                let name = field == .nextStep ? "next step" : "blocker"
                let owner = task.contextIsFromLead(field) ? "" : " (the user wrote it)"
                line += "\n  \(name)\(owner): “\(text)”"
            }
            line += WaitingTell.listLines(waitingTells(to: task, from: leadID), now: now)
            line += taskListBudgetLine(task) + taskListStatusLine(task)
            if let detail = quotaDiagnostic(task, snapshot: snapshot, now: now) { line += "\n  Quota handoff · " + detail }
            lines.append(line)
        }
        let repositories = space.anchors.filter(\.isKnown).map { anchor in
            anchor.name + (anchor.isDefault ? " (default)" : "")
        }
        let header = "\(space.name): \(tasks.isEmpty ? "no task" : tasks.count == 1 ? "1 task" : "\(tasks.count) tasks")."
        let folderLine = "a new folder of its own in \(tasksFolder().path), no git"
        let repositoryLine = repositories.isEmpty
            ? "No repository: each task starts in \(folderLine)."
            : "Repositories: \(repositories.joined(separator: ", ")); \"\(LeadTools.noRepository)\" starts a task in \(folderLine)."
        return ([header] + lines + [repositoryLine]).joined(separator: "\n")
    }

    /// Each sub-task's id and its parent's title, as the sidebar lists them,
    /// a kept agent's too.
    func listedParentTitles(in spaceID: String) -> [String: String] {
        Dictionary(
            workspaceStore.namedParents(in: spaceID).map { (workspaces[$0.key].id, workspaces[$0.value].title) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// list_tasks' words for a task the user keeps as an agent.
    static let residentListing = "kept by the user as an agent: never close it"

    /// list_tasks' words for a task that isn't the Lead's.
    static func notYours(startedByAgent: Bool) -> String {
        startedByAgent ? "not yours (another agent started it)" : "not yours (started by the user)"
    }

    /// How a task's line begins: what it is and where it works.
    func taskListPlace(_ task: WorkspaceState, in space: WorkspaceProfile, parentTitle: String?) -> String {
        var line = "- “\(MissionPromptText.quoted(task.title))”"
        if let parentTitle { line += " · sub-task of “\(MissionPromptText.quoted(parentTitle))”" }
        if let branch = task.gitBranch { line += " · branch \(MissionPromptText.quoted(branch))" }
        if let folder = task.taskFolder {
            line += " · no repository · folder \(MissionPromptText.quoted(folder))"
        } else if let repository = repositoryAnchor(of: task, in: space)?.name {
            line += " · \(repository)"
        }
        return line
    }

    /// A task's line in list_tasks, up to its pull request: its place, and
    /// what its agents do.
    func taskListHead(
        _ task: WorkspaceState, in space: WorkspaceProfile, parentTitle: String?, reference: String? = nil, snapshot: ProcessSnapshot
    ) -> String {
        var line = taskListPlace(task, in: space, parentTitle: parentTitle)
        if let reference { line += " · \(reference)" }
        if task.isResident { line += " · " + Self.residentListing }
        if task.isInactive { line += " · inactive" }
        line += " · " + leadAgentState(of: task, snapshot: snapshot)
        if let effort = task.effort, AgentEffort.reaches(task.columns.compactMap({ $0.runningOrDeferredAgent(snapshot: snapshot) })) {
            line += " · effort \(effort.rawValue)"
        }
        if let pr = task.prInfo {
            line += " · PR #\(pr.number) \(pr.isDraft ? "draft" : pr.state.word)"
            if let ci = pr.ciStatus { line += ", checks \(ci.lowercased())" }
        }
        return line
    }

    /// The questions `mission`'s child got answered, the last
    /// `listedAnswers`, then what it waits on or sent, each on a line of
    /// its own.
    func taskListMissionLine(_ mission: Mission, of task: WorkspaceState, store: MissionStore) -> String {
        // An access answer may hold what only the user could give: not repeated.
        let answers = MissionAnswerContext.answered(in: mission).suffix(Self.listedAnswers).map { pair in
            "\n  answered: “\(MissionAnswerContext.clipped(pair.question.message, Self.listedAnswerLength))” → "
                + (pair.question.questionKind == .access
                    ? "(an access answer, not repeated)"
                    : "“\(MissionAnswerContext.clipped(pair.answer.message, Self.listedAnswerLength))”")
                + MissionAnswerContext.notes(of: pair.answer, owner: "its")
        }.joined()
        return answers + taskListOpenLine(mission, of: task, store: store)
    }

    /// The question `mission`'s child waits on, or the result it sent, on
    /// a line of its own; "" for neither.
    private func taskListOpenLine(_ mission: Mission, of task: WorkspaceState, store: MissionStore) -> String {
        if let question = store.waitingQuestion(childWorkspaceID: task.id, childAgentUUID: mission.childAgentUUID)?.event {
            let isHanded = question.handedToUserBecause != nil
            let notes = [isHanded ? "you handed it over" : nil, question.dismissedAt == nil ? nil : "the user put it aside, unanswered"]
                .compactMap(\.self).joined(separator: "; ")
            let holder = (isHanded ? "asks the user" : "asks you") + (notes.isEmpty ? "" : " (\(notes))")
            return "\n  \(holder), question \(question.id): \(MissionPromptText.listed(question.message, limit: Self.listedMessageLength))"
                + (MissionPromptText.blockLine(of: question, accept: nil).map { "\n  " + $0 } ?? "")
        }
        if mission.status == .completed, let result = mission.events.last(where: { $0.kind == .completed }) {
            return "\n  completed: \(MissionPromptText.listed(result.message, limit: Self.listedMessageLength))"
        }
        return ""
    }

    /// A task's answered questions list_tasks shows, and how long each side.
    static let listedAnswers = 3
    static let listedAnswerLength = 120
    /// A waiting question or a result, each time list_tasks lists its task.
    static let listedMessageLength = 500

    /// Where a task stands, as its row says it: a model's reading of its
    /// last turn's message, or the user's own summary; "" for neither.
    func taskListStatusLine(_ task: WorkspaceState) -> String {
        guard turnStatusEnabled, let status = Self.leadContextText(task.statusLine) else { return "" }
        let source = task.lastSummaryIsManual ? "summary (the user wrote it)" : "last turn, as Sonnet read it"
        return "\n  \(source): “\(status)”"
    }

    /// What a task past its space's week budget (`isOverBudget`) no longer gets, and what its Lead leaves to the user.
    func taskListBudgetLine(_ task: WorkspaceState) -> String {
        isOverBudget(task)
            ? "\n  past its space's week budget: what Nirux types to it by itself (pull request follow-ups, wakes) waits until the user "
                + "lets it go on, or the week's spend falls. Tell it more work only if the user asks"
            : ""
    }

    /// The space's anchor a task works in: its folder is the main
    /// checkout, in it, or one of the worktrees Nirux places beside it
    /// (`<checkout>.<branch>`, see `GitWorktree.create`); the deepest when
    /// anchors nest. No git: a guess.
    func repositoryAnchor(of task: WorkspaceState, in space: WorkspaceProfile) -> SpaceAnchor? {
        let folder = URL(fileURLWithPath: task.cwd).standardizedFileURL.path
        let matches = space.anchors.compactMap { anchor -> (SpaceAnchor, String)? in
            guard let anchorFolder = anchor.folder.map({ URL(fileURLWithPath: $0).standardizedFileURL.path }),
                  folder == anchorFolder || folder.hasPrefix(anchorFolder + "/") || folder.hasPrefix(anchorFolder + ".")
            else { return nil }
            return (anchor, anchorFolder)
        }
        return matches.max { $0.1.count < $1.1.count }?.0
    }

    /// What its agents do: needs the user (and for what), stuck as its row
    /// says in red, working, idle.
    private func leadAgentState(of workspace: WorkspaceState, snapshot: ProcessSnapshot) -> String {
        let agents = agentReadings(of: workspace, snapshot: snapshot)
        if let waiting = agents.first(where: \.needsUser) {
            return "\(waiting.name) · Needs you" + (waiting.dialog.map { " · \($0)" } ?? "")
        }
        // A kept agent's question from before the relaunch, said as a live one is.
        if workspace.isResident, let asking = workspace.columns.first(where: { $0.deferredAgent?.asked != nil }),
           let asked = asking.deferredAgent?.asked {
            let name = asking.taskAgentSelection(foreground: nil)?.label ?? "Its agent"
            return "\(name) · Needs you · \(asked) (at rest since Nirux restarted: a message waits for the user's answer)"
        }
        guard let first = agents.first else {
            let deferred = workspace.columns.compactMap { $0.taskAgentSelection(foreground: nil)?.label }
            let resumes = workspace.isResident && !workspace.columns.contains { needsCodexModeConfirmation($0, in: workspace) }
            let rest = resumes ? " at rest since Nirux restarted (a message resumes it)" : " awaiting Resume"
            return deferred.isEmpty ? "no agent running" : deferred.joined(separator: ", ") + rest
        }
        if let failed = agents.first(where: { $0.failure != nil }), let failure = failed.failure {
            return "\(failed.name) \(failure)"
        }
        if let working = agents.first(where: { $0.status == AgentStatus.working }) { return "\(working.name) working" }
        if let waiting = agents.first(where: { $0.awaitedChecks != nil }), let awaited = waiting.awaitedChecks {
            return "\(waiting.name) \(awaited.leadText)"
        }
        if let quiet = agents.first(where: \.isQuiet) { return "\(quiet.name) is quiet (it may be waiting on you in its terminal)" }
        return "\(first.name) idle"
    }

    /// A row drawn red, in the Lead's words: a silent turn without the
    /// row's advice, an Esc in its terminal, which is the user's.
    private static func leadFailure(_ stuck: SidebarStuckState) -> String? {
        guard stuck.isFailure else { return nil }
        if case .silent = stuck { return stuck.headline }
        return stuck.headline + (stuck.detail.map { " — \($0)" } ?? "")
    }

    /// An agent in front of one of a workspace's columns, or the one that
    /// exited mid-turn there, as list_tasks tells the Lead about it.
    struct AgentReading {
        let name: String
        let status: AgentStatus
        /// What it waits on the user for, in a few words.
        let dialog: String?
        /// What broke, when its row is red (see `leadFailure`): the turn
        /// stopped on an API error, went silent, or its agent exited mid-turn.
        let failure: String?
        /// Stopped without saying why: an agent without hooks may be waiting
        /// on the user in its terminal, or done.
        var isQuiet = false
        /// Since when it reads so (see `clock`), where Nirux knows.
        var since: TimeInterval?
        var awaitedChecks: ChecksAsk.Awaited?

        /// A failure needs the user too, but says what broke instead.
        var needsUser: Bool { dialog != nil || (status == .needsAttention && failure == nil) }

        /// One that waits on the user or failed, since it got blocked; one at work, since its turn started; one at
        /// rest, since its last turn ended.
        func clock(blockedSince: TimeInterval?, turnStartedAt: TimeInterval?, lastTurnEndedAt: TimeInterval?) -> TimeInterval? {
            if needsUser || failure != nil { return blockedSince }
            return status == .working ? turnStartedAt : lastTurnEndedAt
        }
    }

    /// The agents in front of `workspace`'s columns, and those that exited
    /// mid-turn.
    func agentReadings(
        of workspace: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval = Date().timeIntervalSince1970
    ) -> [AgentReading] {
        let awaited = awaitedChecks(in: workspace, snapshot: snapshot, now: now)
        return workspace.columns.compactMap { column in
            guard let pty = column.pty else { return nil }
            let inFront = pty.foregroundProcess(snapshot: snapshot)
            let stuck = sidebarStuckState(of: column, foregroundProcess: inFront, snapshot: snapshot, now: now)
            let foreground = column.shownProcess(inFront: inFront, snapshot: snapshot)
            let failure = stuck.flatMap(Self.leadFailure)
            let wait = pty.agentBlockedWait(now: now, waitThreshold: nil, foreground: foreground)
            // The agent that died, not the shell that took its place in front.
            if let name = stuck?.agentName {
                return AgentReading(name: name, status: .idle, dialog: nil, failure: failure, since: wait?.since)
            }
            guard let foreground, let agent = foreground.agent else { return nil }
            // A question its last turn ended on waits on the user too.
            let activity = pty.taskActivity(foreground: foreground, status: pty.cachedAgentState)
            let dialog: String? = activity.codexChoice?.detailLine ?? (pty.agentVisibleDialog(foreground: foreground)?.reason
                ?? pty.agentAskedQuestion(foreground: foreground))?.shortLabel
                ?? pty.agentTrustPrompt(foreground: foreground).map { _ in "whether to trust its folder (in its terminal)" }
                // What agy reported it waits on (OSC 7501); a failure is
                // `failure`'s.
                ?? wait.flatMap { $0.reason.isFailure ? nil : $0.reason.shortLabel }
            // A turn end found done (or still being read), or one an agent
            // without hooks reported, asks nothing. One that stopped without
            // saying why is quiet: maybe waiting in its terminal (the row
            // keeps its amber).
            let quiet = agent.statusSource == .output
                && pty.cachedAgentState == .needsAttention && pty.agentAttentionReason == nil
            let finished = pty.agentAttentionReason == .turnFinished
            let status = pty.goesOn(foreground: foreground, main: activity) ? AgentStatus.working
                : pty.isQuietTurnEnd || quiet || (finished && activity.status != .working) ? .idle : activity.status
            let name = column.taskAgentSelection(foreground: foreground).flatMap { $0.model == nil ? nil : $0.label } ?? foreground.name
            var reading = AgentReading(name: name, status: status, dialog: dialog, failure: failure, isQuiet: quiet)
            reading.since = reading.clock(
                blockedSince: wait?.since, turnStartedAt: pty.agentTurnStartedAt?.timeIntervalSince1970,
                lastTurnEndedAt: pty.agentLastTurnEndedAt > 0 ? pty.agentLastTurnEndedAt : nil
            )
            reading.awaitedChecks = column.agentUUID.flatMap { awaited[$0] }
            return reading
        }
    }

    // MARK: tell, reply, ask_user

    /// The task of the Lead's space named `name` (as `spaceTask` reads
    /// names) if it reports to this Lead, with its Mission.
    func leadTask(_ name: String, in space: WorkspaceProfile, lead leadID: String) -> (workspace: WorkspaceState, mission: Mission)? {
        spaceTask(name, in: space).flatMap { workspace in leadMission(of: workspace, lead: leadID).map { (workspace, $0) } }
    }

    /// `workspace`'s latest Mission whose parent is this Lead: a Lead started
    /// again doesn't take the former one's tasks over.
    func leadMission(of workspace: WorkspaceState, lead leadID: String) -> Mission? {
        _ = MissionStore.shared.ensureLoaded()
        return MissionStore.shared.missions
            .filter { $0.childWorkspaceID == workspace.id && $0.parentWorkspaceID == leadID && $0.reportsToLead == true }
            .max(by: { $0.createdAt < $1.createdAt })
    }

    /// The Mission `task`'s agent asks and reports through, its latest: never
    /// a Lead's one-way one.
    func ownMission(of task: WorkspaceState) -> Mission? {
        MissionStore.shared.missions.filter { $0.childWorkspaceID == task.id && $0.oneWay != true }
            .max(by: { $0.createdAt < $1.createdAt })
    }

    /// The task of `candidates` named as `namedWorkspace` reads names, with
    /// `mission(of:)`'s Mission: the caller's own tasks only.
    func namedTask(
        _ name: String, among candidates: [WorkspaceState], mission: (WorkspaceState) -> Mission?
    ) -> (workspace: WorkspaceState, mission: Mission)? {
        let owned = candidates.compactMap { workspace in mission(workspace).map { (workspace: workspace, mission: $0) } }
        guard let workspace = namedWorkspace(name, among: owned.map(\.workspace)) else { return nil }
        return owned.first { $0.workspace === workspace }
    }

    /// The workspace of `candidates` named by its branch, else its folder
    /// (a task without a repository, by path as list_tasks shows it), else
    /// its title or folder's name: the first of these that any workspace
    /// answers decides, and only one may answer it (a branch is the focused
    /// terminal's, which another workspace may share).
    func namedWorkspace(_ name: String, among candidates: [WorkspaceState]) -> WorkspaceState? {
        for answers in Self.nameRanks(name) {
            let found = candidates.filter(answers)
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        return nil
    }

    /// How the Lead's tools read `name`, strongest first.
    static func nameRanks(_ name: String) -> [(WorkspaceState) -> Bool] {
        [
            { $0.gitBranch == name },
            { $0.taskFolder == name },
            { workspace in
                workspace.title.caseInsensitiveCompare(name) == .orderedSame
                    || workspace.taskFolder.map { ($0 as NSString).lastPathComponent == name } ?? false
            }
        ]
    }

    /// Whether the Lead's tools reach `workspace` by `name`.
    static func answers(_ workspace: WorkspaceState, to name: String) -> Bool {
        nameRanks(name).contains { $0(workspace) }
    }

    func noLeadTask(_ name: String) -> String {
        "No task of yours is named “\(name)”, or several share that name: use its title or branch from list_tasks "
            + "(its folder, for a task without a repository). "
            + "A task the user started without you doesn't report to you."
    }

    /// Any task of the space, now, or once another task's pull request
    /// merges (`after`, see NiruxShellView+MergeWaits).
    private func leadTell(
        _ arguments: [String: Any], in space: WorkspaceProfile, lead: NewTask.MissionParent, answer: @escaping LeadAnswer
    ) {
        let name = LeadTools.string(arguments, "task") ?? ""
        let message = LeadTools.string(arguments, "message") ?? ""
        guard let workspace = spaceTask(name, in: space) else { return answer(noSpaceTask(name, in: space), true) }
        if let after = LeadTools.string(arguments, "after") {
            return holdTell(message, to: workspace, after: after, in: space, lead: lead, now: Date().timeIntervalSince1970, answer: answer)
        }
        tellTask(message, to: workspace, lead: lead, answer: answer)
    }

    /// The Lead's tell to `workspace`. One with a live Mission of its own
    /// (its agent's column and its parent's terminal open) gets it as an
    /// instruction on that Mission from the Lead, as its parent's tell would
    /// come; any other through the Lead's one-way Mission, to the Claude
    /// Code running in it. `id`: the message's, for life.
    func tellTask(
        _ message: String, id: String = UUID().uuidString, to workspace: WorkspaceState, lead: NewTask.MissionParent,
        answer: @escaping LeadAnswer
    ) {
        if let mission = leadMission(of: workspace, lead: lead.workspaceID) {
            return sendInstruction(message, id: id, to: workspace, in: mission, answer: answer)
        }
        let title = MissionPromptText.quoted(workspace.title)
        if let refusal = leadRefusal(for: workspace, title: title) { return answer(refusal, true) }
        let handoffsEnabled = Self.currentMissionHandoffsEnabled()
        if let own = ownMission(of: workspace), workspace.columns.contains(where: { $0.agentUUID == own.childAgentUUID }) {
            guard own.deliveryAgent != nil else { return answer(Self.deliversOnlyToKnownAgents(title, runs: own.childAgentKind), true) }
            if own.isCarried(handoffsEnabled: handoffsEnabled),
               let parent = requestingTerminal(workspaceID: own.parentWorkspaceID, agentUUID: own.parentAgentUUID)?.workspace {
                // Typed, it reopens a finished sub-task, which counts against its task's limit again.
                if own.status == .completed, own.reportsToTask == true, runningSubtaskCount(of: parent) >= TaskTools.maxRunningSubtasks {
                    let parentTitle = MissionPromptText.quoted(parent.title)
                    return answer("“\(title)” completed, and its task “\(parentTitle)” already runs \(TaskTools.maxRunningSubtasks) "
                        + "sub-tasks, the most: your message would put it back to work. Tell “\(parentTitle)” instead, or wait "
                        + "for one of them to complete.", true)
                }
                return sendInstruction(message, id: id, to: workspace, in: own, from: lead, handoffsEnabled: handoffsEnabled, answer: answer)
            }
        }
        let snapshot = ProcessSnapshot()
        guard !snapshot.isEmpty else { return answer("Nirux couldn't read the running processes: call again in a moment.", true) }
        guard let (agentUUID, kind) = workspace.columns.lazy.compactMap({ column in
            column.agentUUID.flatMap { uuid in column.missionAgent(snapshot: snapshot).map { (uuid, $0) } }
        }).first
        else { return answer("Nirux delivers messages only to Claude Code, Codex or Antigravity, and “\(title)” runs none.", true) }
        guard let mission = oneWayMission(to: workspace, agentUUID: agentUUID, kind: kind, from: lead) else {
            return answer("Nirux couldn’t record the message: try again.", true)
        }
        sendInstruction(message, id: id, to: workspace, in: mission, handoffsEnabled: handoffsEnabled, answer: answer)
    }

    /// Why the Lead may not act on `workspace`, which doesn't report to it:
    /// a link from outside Nirux opened it (its agent acts for whoever sent
    /// the link), or it isn't a task.
    func leadRefusal(for workspace: WorkspaceState, title: String) -> String? {
        if workspace.isWaitingTask { return "“\(title)” hasn’t started yet." }
        if workspace.startedOutsideNirux { return "“\(title)” was opened by a link from outside Nirux: leave it to the user." }
        guard Self.isTask(workspace) else {
            return "“\(title)” isn't a task (a worktree of one of the space's repositories, or a task's folder): ask the user instead."
        }
        return nil
    }

    static func deliversOnlyToKnownAgents(_ title: String, runs kind: String) -> String {
        "Nirux delivers messages only to a Claude Code, Codex or Antigravity task; “\(title)” runs \(kind)."
    }

    /// The Lead's one-way Mission to `workspace`'s agent, made at its first tell.
    private func oneWayMission(
        to workspace: WorkspaceState, agentUUID: String, kind: CodingAgent, from lead: NewTask.MissionParent
    ) -> Mission? {
        let store = MissionStore.shared
        if let mission = store.missions.last(where: { mission in
            mission.oneWay == true && mission.parentWorkspaceID == lead.workspaceID && mission.parentAgentUUID == lead.agentUUID
                && mission.childWorkspaceID == workspace.id && mission.childAgentUUID == agentUUID && mission.childAgentKind == kind.rawValue
        }) { return mission }
        return store.create(MissionCreationRequest(
            id: UUID().uuidString, parentWorkspaceID: lead.workspaceID, parentAgentUUID: lead.agentUUID,
            childWorkspaceID: workspace.id, childAgentUUID: agentUUID, childAgentKind: kind.rawValue,
            branch: workspace.gitBranch ?? workspace.title, oneWay: true
        ), enabled: false)
    }

    /// Who `task`'s agent, reached through `mission`, asks and reports to:
    /// the parent of the Mission it reports through while that terminal is
    /// open, else the user. Through a one-way Mission, that is the task's own
    /// Mission, if its agent is the one reached.
    private func answerer(of task: WorkspaceState, reachedThrough mission: Mission, handoffsEnabled: Bool) -> String {
        let reporting = mission.oneWay == true ? ownMission(of: task).flatMap { $0.childAgentUUID == mission.childAgentUUID ? $0 : nil } : mission
        guard let reporting, reporting.isCarried(handoffsEnabled: handoffsEnabled),
              let parent = requestingTerminal(workspaceID: reporting.parentWorkspaceID, agentUUID: reporting.parentAgentUUID)?.workspace
        else { return "the user" }
        return "“\(MissionPromptText.quoted(parent.title))”, which started it"
    }

    /// Types `message` into the prompt of `mission`'s child, `workspace`:
    /// for its parent (a Lead's `tell`, or a task's), or for `lead`, a
    /// space's Lead telling a task that reports to another agent.
    func sendInstruction(
        _ message: String, id: String = UUID().uuidString, to workspace: WorkspaceState, in mission: Mission,
        from lead: NewTask.MissionParent? = nil, handoffsEnabled: Bool = NiruxShellView.currentMissionHandoffsEnabled(), answer: @escaping LeadAnswer
    ) {
        guard let agent = mission.deliveryAgent else {
            return answer(Self.deliversOnlyToKnownAgents(workspace.title, runs: mission.childAgentKind), true)
        }
        // Typed as it is: a Lead's line heads one to a task that isn't its.
        if agent == .agy, mission.oneWay != true, lead == nil, MissionPromptText.startsWithSlashCommand(message) {
            return answer("Antigravity runs a slash command itself, with no turn to end, which would hold the messages after it: "
                + "ask “\(workspace.title)” in words instead.", true)
        }
        if agent == .codex, missionEnd(mission, parent: false)?.column?.runsUnprovableCodex(snapshot: ProcessSnapshot()) == true {
            return answer("“\(workspace.title)”’s Codex was started without a prompt, so Nirux can't tell which of its conversations "
                + "is the task's: give the message to the user instead.", true)
        }
        let instruction = MissionEvent(
            id: id, missionID: mission.id,
            childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID,
            parentWorkspaceID: mission.parentWorkspaceID, parentAgentUUID: mission.parentAgentUUID,
            kind: .instruction, message: message, timestamp: Date().timeIntervalSince1970
        )
        guard case .accepted(let accepted) = MissionStore.shared.process(instruction, enabled: handoffsEnabled, lead: lead) else {
            return answer("Nirux couldn’t record the message: try again.", true)
        }
        // Read while it rests: the conversation it will resume.
        noteConversation(of: mission, forInstruction: instruction.id)
        let resting = accepted.flatMap { resumeRestingRecipient(of: $0) }
        typeMissionMessages()
        let recorded = MissionStore.shared.missions.lazy.flatMap(\.events).first { $0.id == id }
        let typed = recorded?.childConsumedAt != nil
        let notYours = mission.oneWay == true || lead != nil
            ? " It doesn't report to you: Nirux marks the message as yours, and its questions and its result still go to "
                + "\(answerer(of: workspace, reachedThrough: mission, handoffsEnabled: handoffsEnabled))."
            : ""
        let sent = agent == .codex
            ? (typed ? "Nirux handed it to “\(workspace.title)”’s Codex, which starts it as a prompt."
                : missionWaits.typing.contains(instruction.id)
                ? "Nirux is handing it to “\(workspace.title)”’s Codex, which starts it as a prompt; a line tells you if Codex "
                    + "doesn't start it."
                : "Nirux hands it to “\(workspace.title)”’s Codex once its turn is over, a day at most; past an hour, "
                    + "a line tells you what holds it.") + " Codex takes it as text: a slash command doesn't run there."
            : typed ? "Nirux typed it into “\(workspace.title)”’s prompt."
            : missionWaits.handedToHooks[instruction.id] != nil
            ? "Nirux handed it to “\(workspace.title)”’s Claude Code without typing it: Claude takes it at its next step, mid-turn too."
            : missionWaits.typing.contains(instruction.id)
            ? "Nirux is typing it into “\(workspace.title)”’s prompt as its agent reads it; a line tells you if it doesn't all go in."
            : "Nirux types it into “\(workspace.title)”’s prompt at its next free prompt, a day at most; past an hour, "
                + "a line tells you what holds it."
        let takesBack = recorded.map { waitsForPrompt($0) && mission.lead(sending: $0) != nil } == true
            ? " withdraw_tell takes it back while it waits: message \(id)." : ""
        answer((resting.map { Self.restingText($0, title: workspace.title) } ?? "") + sent + takesBack + notYours, false)
    }

    /// Records the conversation `mission`'s child holds, for its instruction
    /// `id` (`MissionEvent.childSessionID`): from the agent the status
    /// refresh last saw in front, without reading the process table.
    func noteConversation(of mission: Mission, forInstruction id: String) {
        guard let column = missionEnd(mission, parent: false)?.column,
              let held = conversation(of: column, foreground: column.lastForegroundAgent) else { return }
        MissionStore.shared.noteConversation(held, ofInstruction: id)
    }

    private func leadReply(_ arguments: [String: Any], in space: WorkspaceProfile, lead leadID: String, answer: @escaping LeadAnswer) {
        let questionID = LeadTools.string(arguments, "question") ?? ""
        let store = MissionStore.shared
        _ = store.ensureLoaded()
        let spaceWorkspaces = Set(workspaces.filter { $0.profileID == space.id }.map(\.id))
        guard let mission = store.missions.first(where: { mission in
            mission.reportsToLead == true && mission.parentWorkspaceID == leadID && spaceWorkspaces.contains(mission.childWorkspaceID)
                && mission.events.contains { $0.id == questionID && $0.kind == .question }
        }) else {
            return answer("No question “\(questionID)” from one of your tasks: copy its id from the [Nirux Mission] message or list_tasks.", true)
        }
        sendReply(arguments, to: questionID, in: mission, answer: answer)
    }

    /// Answers `questionID`, a question of `mission`'s child, for its
    /// parent: a Lead's reply, or a task's. `arguments` hold the answer, or
    /// accept the question's recommendation.
    func sendReply(_ arguments: [String: Any], to questionID: String, in mission: Mission, answer: @escaping LeadAnswer) {
        let store = MissionStore.shared
        let earlier = store.response(to: questionID)
        guard earlier == nil || mission.reportsToLead == true, mission.status == .active,
              let question = mission.events.first(where: { $0.id == questionID && $0.kind == .question })
        else {
            return answer("That question was already answered (perhaps by the user), or its task completed. Don't send it again.", true)
        }
        let accepts = LeadTools.accepts(arguments) == true
        guard let message = accepts ? question.acceptableRecommendation : LeadTools.string(arguments, "message") else {
            return answer(MissionEventCLI.nothingToAccept(question, field: "message", handOver: "hand it over with ask_user"), true)
        }
        let title = workspaces.first { $0.id == mission.childWorkspaceID }?.title ?? mission.branch
        if let reason = earlier.flatMap({ whyAnswerStays($0, to: question, of: mission, title: MissionPromptText.quoted(title)) }) {
            return answer("Nothing changed: \(reason).", true)
        }
        var response = MissionEvent(
            id: UUID().uuidString, missionID: mission.id,
            childWorkspaceID: mission.childWorkspaceID, childAgentUUID: mission.childAgentUUID,
            parentWorkspaceID: mission.parentWorkspaceID, parentAgentUUID: mission.parentAgentUUID,
            kind: .response, message: message, inReplyTo: questionID, timestamp: Date().timeIntervalSince1970
        )
        response.acceptedRecommendation = accepts ? true : nil
        guard case .accepted(let accepted) = store.process(response, enabled: Self.currentMissionHandoffsEnabled(), replacing: earlier) else {
            return answer("Nirux couldn’t record the answer: try again." + (earlier == nil ? "" : " Your first one still goes."), true)
        }
        if let earlier { withdrawLetter(earlier.id, at: MissionWaitHook.mailbox.places()[earlier.id]) }
        // Here for the answer's words: handleMissionEvent then finds it resumed.
        let resting = accepted.flatMap { resumeRestingRecipient(of: $0) }
        if let accepted, handleMissionEvent(accepted.mission, event: accepted.event) {
            store.markDelivered(eventID: accepted.event.id)
        }
        typeMissionMessages()
        updateSidebar()
        let handed = accepted.map { missionWaits.handedToHooks[$0.event.id] != nil } ?? false
        answer((resting.map { Self.restingText($0, title: title) } ?? "")
            + (earlier == nil ? "" : "Replaced your first answer, never typed. ")
            + (accepts ? "Its recommendation sent as your answer" : "Answer sent")
            + (handed ? ": Nirux handed it to “\(title)”’s Claude Code, which takes it at its next step."
                : ": Nirux types it into “\(title)”’s prompt once its turn is over."), false)
    }

    private func leadAskUser(_ arguments: [String: Any], in space: WorkspaceProfile, lead leadID: String, answer: @escaping LeadAnswer) {
        let name = LeadTools.string(arguments, "task") ?? ""
        let why = LeadTools.string(arguments, "why") ?? ""
        guard let (workspace, mission) = leadTask(name, in: space, lead: leadID) else { return answer(noLeadTask(name), true) }
        handQuestionToUser(of: workspace, in: mission, because: why, answer: answer)
    }

    /// Hands the question `mission`'s child, `workspace`, waits on to the
    /// user, for its parent: a Lead's `ask_user`, or a task's.
    func handQuestionToUser(of workspace: WorkspaceState, in mission: Mission, because why: String, answer: @escaping LeadAnswer) {
        guard let question = mission.waitingQuestion else {
            return answer("“\(workspace.title)” has no question waiting: ask the user here, in this conversation.", true)
        }
        guard question.dismissedAt == nil else {
            return answer("The user already put “\(workspace.title)”’s question aside, unanswered: their row won’t ask it again. "
                + "Answer it yourself with reply, or ask the user here, in this conversation.", true)
        }
        guard MissionStore.shared.handToUser(questionID: question.id, because: why) != nil else {
            return answer("Nirux couldn’t hand the question over: try again.", true)
        }
        updateSidebar()
        answer("Handed to the user: “\(workspace.title)”’s row is amber with your reason. Their answer goes to the task, "
            + "and a line comes to you.", false)
    }

    // MARK: set_task_context

    /// The next step and blocker of any task of the space: what the user
    /// wrote by hand stays theirs.
    private func leadSetTaskContext(
        _ arguments: [String: Any], in space: WorkspaceProfile, lead leadID: String, answer: @escaping LeadAnswer
    ) {
        let name = LeadTools.string(arguments, "task") ?? ""
        guard let workspace = spaceTask(name, in: space) else { return answer(noSpaceTask(name, in: space), true) }
        if leadMission(of: workspace, lead: leadID) == nil,
           let refusal = leadRefusal(for: workspace, title: MissionPromptText.quoted(workspace.title)) {
            return answer(refusal, true)
        }
        var done: [String] = []
        var kept: [String] = []
        var changed = false
        for (field, key, label) in [(WorkspaceState.ContextField.nextStep, "next_step", "next step"), (.blocker, "blocker", "blocker")] {
            guard case let text?? = LeadTools.contextText(arguments, key) else { continue }
            switch workspace.setContextByLead(field, text) {
            case .set(let value):
                changed = true
                done.append("\(label) set to “\(MissionPromptText.quoted(value))”")
            case .cleared:
                changed = true
                done.append("\(label) cleared")
            case .unchanged: done.append("\(label) unchanged")
            case .keptUsers(let value): kept.append("\(label) (“\(Self.leadContextText(value) ?? "")”)")
            }
        }
        if changed {
            updateSidebar()
            saveState()
        }
        let title = MissionPromptText.quoted(workspace.title)
        var text = done.isEmpty ? "" : "“\(title)”: " + done.joined(separator: ", ") + "."
        if !kept.isEmpty {
            text += (text.isEmpty ? "" : " ") + "The user wrote “\(title)”’s " + kept.joined(separator: " and ")
                + " by hand: Nirux keeps theirs until they clear it. Don't send it again; if it's out of date, tell them here."
        }
        answer(text, !changed && !kept.isEmpty)
    }

    /// A next step, blocker or status line for the Lead's prompt: one line, cut at `maxReadContextLength`.
    static func leadContextText(_ text: String?) -> String? {
        text.flatMap { AgentText.clean(MissionPromptText.quoted($0), maxLength: LeadTools.maxReadContextLength) }
    }

    // MARK: queue_merge

    /// `afterRead`: the Board's open pull requests were just read for it.
    private func leadQueueMerge(
        _ arguments: [String: Any], in space: WorkspaceProfile, parent: NewTask.MissionParent, afterRead: Bool = false,
        answer: @escaping LeadAnswer
    ) {
        guard let numbers = LeadTools.pullRequestNumbers(arguments), let cadence = LeadTools.queueCadence(arguments) else {
            return answer("Invalid pull requests or queue cadence.", true)
        }
        guard let board = projectBoardLocation(projectID: space.id)?.board else {
            return answer("\(space.name)'s Board isn't open: ask the user to open it (⌃⌘B), then try again.", true)
        }
        guard board.loaded != nil else { return answer("The Board is still loading: try again in a moment.", true) }
        guard let chosen = leadQueueRepository(LeadTools.string(arguments, "repo"), sections: board.sections, answer: answer) else { return }
        let replace = LeadTools.optionalFlag(arguments, "replace") == true
        let enabled = mergeRights(inSpace: space.id).contains(.leadStartsQueue)
        guard !replace || enabled else {
            return answer("Replacing the Board selection requires enabling Lead auto-start in Space Settings › Lead.", true)
        }
        if mergeQueueConfirmation != nil {
            return answer("A merge queue's confirmation sheet is already open: wait for the user.", true)
        }
        guard mergeQueueQuit == nil else { return answer("Nirux is quitting.", true) }
        guard let settings = board.loaded(for: chosen.section)?.queueSettings, settings.gitHubRepository == chosen.gitHub else {
            let problem = board.loaded(for: chosen.section)?.queueStartProblemForAgent ?? "Board Settings aren't set up for it yet. Tell the user."
            return answer("\(chosen.name)'s merge queue can't start: \(problem)", true)
        }
        let reads = board.reads[chosen.section.id]
        if let reads {
            if !afterRead, !reads.openListHolds(numbers, now: Date()) {
                // Held until the read lands: a Board closed meanwhile still answers.
                return board.readOpenPullRequests(section: chosen.section.id) { [self, board] in
                    guard isSpaceLead(parent, spaceID: space.id) else {
                        return answer("This terminal no longer belongs to the space’s Lead.", true)
                    }
                    // Another repository or other settings saved meanwhile aren't what the Lead asked for.
                    guard projectBoardLocation(projectID: space.id)?.board === board,
                          board.section(id: chosen.section.id)?.slot == chosen.section.slot,
                          board.loaded(for: chosen.section)?.queueSettings == settings else {
                        return answer("\(chosen.name)'s Board closed or its queue settings changed while Nirux read its pull requests: "
                            + "check the Board, then try again.", true)
                    }
                    leadQueueMerge(arguments, in: space, parent: parent, afterRead: true, answer: answer)
                }
            }
            guard reads.openPullRequests != nil, reads.errors[.openPullRequests] == nil else {
                let failure = reads.errors[.openPullRequests]
                let next = switch failure {
                case .rateLimited(let reset?)?: "try again after \(reset.formatted(date: .omitted, time: .shortened))"
                case let failure? where !DailyPass.mayPassLater(failure): "tell the user"
                default: "try again"
                }
                return answer("Nirux couldn't read the open pull requests of \(chosen.name)" + (failure.map { " (\($0.message))" } ?? "")
                    + ": nothing was queued, \(next).", true)
            }
            // An incomplete list (capped, a row unreadable) can't say one isn't open: the preflight reads each.
            if let open = reads.completeOpenNumbers {
                let unknown = numbers.filter { !open.contains($0) }
                guard unknown.isEmpty else {
                    return answer(unknown.map { "#\($0)" }.joined(separator: ", ") + " isn't an open pull request of \(chosen.name).", true)
                }
            }
        }
        let controller = mergeQueue(projectID: space.id, repository: chosen.gitHub)
        controller.refreshSavedForLead()
        let automatic = controller.client.allowsLeadStart && enabled
        let place = MergeAskPlace(controller: controller, board: board, section: chosen.section, settings: settings)
        let asksAgain = LeadTools.optionalFlag(arguments, "ask_again") == true
        let heads = numbers.map { number in (number, reads?.openPullRequests?.first { $0.number == number }?.headOid) }
        if let underWay = mergesUnderWay(heads, in: controller) { return answer(underWay, false) }
        // Only a no the setting gives way to: with no right the user is asked anyway.
        var refused: [Int] = []
        if automatic {
            do {
                refused = try numbers.filter { number in
                    try (mergeRefusedAt(number, in: controller.key) != nil || isUnticked(number, in: controller.key)) && !controller.holds(number)
                }
            } catch {
                return answer("Nothing was queued. \(Self.unreadRefusals(error)) Tell the user.", true)
            }
            leaveOutRefused(controller)
        }
        // A train that waits to be resumed goes on as it was confirmed when the Lead asks for its pull requests again.
        // With other Board Settings it isn't resumed: these go through a Start, as any others.
        if cadence == .train, let train = controller.resumableTrain(with: settings), let riding = controller.saved?.riding,
           Set(riding).isSubset(of: numbers) {
            let named = { (numbers: [Int]) -> String in numbers.map { "#\($0)" }.joined(separator: ", ") }
            let waits: String = "\(chosen.name)'s \(train.name) waits to be resumed with \(named(riding))"
            guard automatic else { return answer(waits + ": tell the user, who presses Resume on the Board.", false) }
            guard train.resumes < MergeQueue.Limits.leadResumes else {
                return answer(waits + ", and was \(train.resumes) times already: tell the user, who presses Resume on the Board.", true)
            }
            let pass = leadResumePass(controller)
            guard covers(pass, resuming: controller) else {
                return answer(waits + ". One has no local code review, and “\(MergeRight.leadSkipsLocalReview.title)” is off in Space Settings › Lead: "
                    + "tell the user, who presses Resume on the Board.", true)
            }
            let waiting: [MergeQueue.Entry] = controller.saved?.entries.filter { $0.step == .waiting } ?? []
            let behind: [Int] = waiting.map(\.number).filter(controller.selection.contains)
            let agreedAgain = mergeAsks.yeses[controller.key].filter { $0.value.stage == .standing }
            let takenBack: [Int] = controller.saved?.entries.filter { $0.isTakenBack && numbers.contains($0.number) && agreedAgain[$0.number] == nil }
                .map(\.number) ?? []
            if let refusal = controller.resume(settings: settings, pass: pass) {
                return answer("\(chosen.name)'s \(train.name) can't be resumed: \(refusal.message)", true)
            }
            dismissedMergeQueueNotices.remove(controller.key)
            mergeQueueDidChange(projectID: space.id)
            let others: [Int] = numbers.filter { !(riding + behind + takenBack).contains($0) }
            let resumed: String = riding.count == train.parts.count
                ? "Resumed \(chosen.name)'s \(train.name) with \(named(riding)) on its commit: its checks are read again, "
                    + "nothing is composed anew."
                : "Resumed \(chosen.name)'s queue: \(train.name) closes, for the pull requests the user said no to, and "
                    + "\(named(riding)) ride\(riding.count == 1 ? "s" : "") a new one."
            let after: String = behind.isEmpty ? "" : " \(named(behind)) ride\(behind.count == 1 ? "s" : "") the train after."
            let again: String = others.isEmpty ? ""
                : others.count == 1 ? " \(named(others)) isn't in this queue: queue it again now, for the train after."
                : " \(named(others)) aren't in this queue: queue them again now, for the train after."
            let out: String = takenBack.isEmpty ? ""
                : " The user said no to \(named(takenBack)): leave \(takenBack.count == 1 ? "it" : "them") out unless they bring it up."
            return answer(resumed + after + again + out, false)
        }
        // What the user said no to is asked on a card, and the others leave at once: `ask_again` brings back the card only.
        if !refused.isEmpty {
            let others = numbers.filter { !refused.contains($0) }
            let queueOthers: LeadAnswer = { [self] asked, isError in
                guard !others.isEmpty else { return answer(asked, isError) }
                var rest = arguments
                rest["prs"] = others
                let queue = { [self] in
                    leadQueueMerge(rest, in: space, parent: parent, afterRead: true) { answer($0 + " " + asked, $1) }
                }
                pendingQueuePreflights.contains(place.key) ? mergeAsks.afterRead[place.key, default: []].append(queue) : queue()
            }
            return askToMerge(refused, cadence: cadence, at: place, for: parent, again: asksAgain, orSheet: {
                queueOthers("The user said no to \(refused.map { "#\($0)" }.joined(separator: ", ")), and no card can ask them again now: tell them.", true)
            }, answer: queueOthers)
        }
        if controller.takesAdditions, cadence == .train, let engine = controller.engine {
            // What rides or landed is the queue's own. One that waits for a later train, or left one, is read again:
            // it rides at the head it has now.
            let fresh = numbers.filter { !engine.holds($0) }
            guard !fresh.isEmpty else {
                return answer(numbers.map { "#\($0)" }.joined(separator: ", ") + " already in \(chosen.name)'s running queue.", false)
            }
            if automatic {
                return readLeadQueueAddition(controller, board: board, section: chosen.section, settings: settings,
                                             numbers: fresh, parent: parent, answer: answer)
            }
            let openSheet = { [self] in
                fresh.forEach { controller.addToSelection($0, repository: chosen.gitHub, by: .lead) }
                requestMergeQueueStart(board: board, section: chosen.section.id, by: .lead, leadAsks: fresh)
                guard mergeQueueConfirmation != nil else {
                    return answer("Nirux couldn't open the sheet that adds to \(chosen.name)'s running train: tell the user.", true)
                }
                answer("The sheet that adds to \(chosen.name)'s running train is open with "
                    + (controller.additions + fresh.filter { !controller.additions.contains($0) }).map { "#\($0)" }.joined(separator: ", ")
                    + ". They ride the train after the one running once the user confirms.", false)
            }
            return enabled ? openSheet()
                : askToMerge(fresh, cadence: .train, at: place, for: parent, again: asksAgain, orSheet: openSheet, answer: answer)
        }
        guard !controller.isRunning, !controller.runsElsewhere, !controller.isRepositoryBusy(chosen.gitHub) else {
            return answer("\(chosen.name)'s merge queue is running: propose these once it ends.", true)
        }
        if let open = reads?.completeOpenNumbers { controller.pruneSelection(keepingOpen: open) }
        // The user's own list stays theirs: the same one again is only asked about.
        let current = controller.selection(for: chosen.gitHub)
        guard replace || controller.nextList.isLeads || (!automatic && current == numbers) else {
            return answer("The user is preparing \(chosen.name)'s queue (" + current.map { "#\($0)" }.joined(separator: ", ")
                + "): suggest yours to them in this conversation instead.", true)
        }
        if automatic, !replace, let refusal = leftTrainRefusal(controller, settings: settings, numbers: numbers) {
            return answer("\(chosen.name)'s " + refusal, true)
        }
        if automatic {
            return readLeadQueueStart(controller, board: board, section: chosen.section, settings: settings,
                                      numbers: numbers, cadence: cadence, replace: replace, parent: parent, answer: answer)
        }
        let openSheet = { [self] in
            presentLeadQueueProposal(controller, board: board, section: chosen.section, numbers: numbers, cadence: cadence, answer: answer)
        }
        // A build that starts none by itself keeps the sheet where the space allows the start.
        if enabled { return openSheet() }
        askToMerge(numbers, cadence: cadence, at: place, for: parent, again: asksAgain, orSheet: openSheet, answer: answer)
    }

    /// A queue started without a sheet would take the place of a train left
    /// to resume, and leave it open: the user's to ask for. With other Board
    /// Settings, a Start with all its pull requests is how it goes on.
    private func leftTrainRefusal(
        _ controller: MergeQueueController, settings: BoardConfig.QueueSettings, numbers: [Int]
    ) -> String? {
        guard let train = controller.resumableTrain, let riding = controller.saved?.riding else { return nil }
        let resumes = controller.resumableTrain(with: settings) != nil
        guard resumes || !Set(riding).isSubset(of: numbers) else { return nil }
        let isUsers = resumes && train.resumes >= MergeQueue.Limits.leadResumes
        return "\(train.name) waits to be resumed, and another queue would leave it open: "
            + (isUsers ? "tell the user, who presses Resume on the Board."
                : "first queue " + riding.map { "#\($0)" }.joined(separator: ", ")
                    + " again with cadence train, then the others ride the train after.")
    }

    private func presentLeadQueueProposal(
        _ controller: MergeQueueController, board: ProjectBoardController, section: BoardSections.Section,
        numbers: [Int], cadence: MergeQueue.Cadence, answer: LeadAnswer
    ) {
        controller.proposeSelection(numbers, repository: controller.queueRepository)
        leadQueueProposals[Self.queueProposalKey(controller.key)] = numbers
        requestMergeQueueStart(board: board, section: section.id, cadence: cadence, by: .lead)
        guard mergeQueueConfirmation != nil else {
            return answer("Nirux couldn't open the merge queue's sheet (the Board may need its settings): tell the user.", true)
        }
        let next = controller.isDryRun ? "The user can review it and click Start Dry Run. This build makes no merges."
            : "Nothing merges until the user clicks Start."
        answer("The confirmation sheet of \(controller.queueRepository.ownerAndName)'s merge queue is open with "
            + numbers.map { "#\($0)" }.joined(separator: ", ") + ". " + next, false)
    }

    private func readLeadQueueStart(
        _ controller: MergeQueueController, board: ProjectBoardController, section: BoardSections.Section,
        settings: BoardConfig.QueueSettings, numbers: [Int], cadence: MergeQueue.Cadence,
        replace: Bool, parent: NewTask.MissionParent, answer: @escaping LeadAnswer
    ) {
        let key = controller.key
        let previousList = controller.nextList
        let isRead = readQueuePreflight(controller, board: board, section: section, settings: settings, numbers: numbers, cadence: cadence) { [self] reading, problem in
            if let problem = leadQueuePermissionProblem(parent, spaceID: key.projectID) ?? problem { return answer(problem, true) }
            controller.refreshSavedForLead()
            let left = controller.saved?.resumableTrain?.leftBehind ?? ""
            guard controller.nextList == previousList, !controller.isRepositoryBusy(key.repository),
                  !controller.runsElsewhere, !controller.isRunning else {
                return answer("The queue or its selection changed during preflight. Review it on the Board.", true)
            }
            if let refusal = startByLeadsRight(reading, numbers: numbers, cadence: cadence, joining: false, in: controller) {
                if replace, case .invalidSettings = refusal {
                    return presentLeadQueueProposal(controller, board: board, section: section, numbers: numbers, cadence: cadence) { text, error in
                        answer(refusal.message + " " + text, error)
                    }
                }
                return answer("The Lead couldn’t start the queue. " + refusal.message + " Review the queue on the Board.", true)
            }
            answer("Started the " + cadence.title + " merge queue for " + settings.repository + " with "
                + numbers.map { "#\($0)" }.joined(separator: ", ") + ". Stop is available on the Board and status bar. "
                + "A line comes to you when it ends, or stops by itself: don't wait for it awake." + left, false)
        }
        if !isRead { answer(Self.queuePreflightUnderWay, true) }
    }
}

// MARK: - queue_merge while a train runs

extension NiruxShellView {
    fileprivate func leadQueuePermissionProblem(_ parent: NewTask.MissionParent, spaceID: String) -> String? {
        isSpaceLead(parent, spaceID: spaceID) && mergeRights(inSpace: spaceID).contains(.leadStartsQueue) ? nil
            : "The Lead no longer has permission to start this queue."
    }

    /// Without the user, what the space's rights cover: a queue of its own, or the train after the one running.
    func startByLeadsRight(
        _ reading: MergeQueue.ConfirmationReading, numbers: [Int], cadence: MergeQueue.Cadence, joining isAddition: Bool,
        in controller: MergeQueueController
    ) -> MergeQueueController.StartRefusal? {
        let key = controller.key, withoutReview = mergeRights(inSpace: key.projectID).contains(.leadSkipsLocalReview)
        // Taken off since GitHub was asked.
        if let number = numbers.first(where: { isUnticked($0, in: key) }) { return .invalidEntry("The user unticked #\(number) on their card.") }
        let pass = Self.leadPass(lacksReview: reading.lacksReview)
        let refusal = isAddition
            ? controller.addUnattended(reading, numbers: numbers, allowWithoutLocalReview: withoutReview, pass: pass)
            : controller.startUnattended(reading, numbers: numbers, cadence: cadence, allowWithoutLocalReview: withoutReview, pass: pass)
        guard refusal == nil else { return refusal }
        if !isAddition { dismissedMergeQueueNotices.remove(key) }
        mergeQueueDidChange(projectID: key.projectID)
        if isAddition { forecastNextTrain(controller) }
        return nil
    }

    /// The reads and checks of a Lead's Start, then the pull requests wait
    /// in the running queue for the train after the one running.
    fileprivate func readLeadQueueAddition(
        _ controller: MergeQueueController, board: ProjectBoardController, section: BoardSections.Section,
        settings: BoardConfig.QueueSettings, numbers: [Int], parent: NewTask.MissionParent, answer: @escaping LeadAnswer
    ) {
        let key = controller.key
        let isRead = readQueuePreflight(controller, board: board, section: section, settings: settings, numbers: numbers, cadence: .train) { [self] reading, problem in
            if let problem = leadQueuePermissionProblem(parent, spaceID: key.projectID) ?? problem { return answer(problem, true) }
            if let refusal = startByLeadsRight(reading, numbers: numbers, cadence: .train, joining: true, in: controller) {
                return answer("The Lead couldn’t add to the running train. " + refusal.message, true)
            }
            answer(settings.repository + "'s running queue has " + numbers.map { "#\($0)" }.joined(separator: ", ")
                + " for the train after the one running, composed on " + settings.baseBranch
                + "’s tip once it has landed. The running train isn’t changed.", false)
        }
        if !isRead { answer(Self.queuePreflightUnderWay, true) }
    }
}

/// A task a Lead proposes (see `NiruxShellView.pendingLeadProposals`).
struct LeadProposal: Equatable {
    enum Repository: Equatable {
        case named(key: String)
        /// `repo: "none"`: No Repository, a folder of its own.
        case noRepository
        /// The space had none: the sheet picks its default when it shows
        /// (one may have been added meanwhile).
        case spaceDefault

        var key: String? {
            if case .named(let key) = self { return key }
            return nil
        }
    }

    let spaceID: String
    let repository: Repository
    let description: String
    var options = NewTask.StartOptions()
    let templateName: String?
    let parent: NewTask.MissionParent
    /// A task's agent proposed it, a sub-task of this task (its
    /// workspace's id); nil for a Lead's proposal.
    var subtaskOf: String?
    var selection: TaskAgentSelection?
    /// start_task's plan_line: the task takes that planned session's place.
    var planLine: String?

    /// What the sheet shows: the description under its title, when one was
    /// given (the sheet names a task after its first line).
    var sheetDescription: String {
        guard let title = options.title, description.firstLine != title else { return description }
        return title + "\n\n" + description
    }

}

extension ColumnState {
    /// The agent Nirux delivers Mission messages to that this column runs,
    /// or will once restored.
    func missionAgent(snapshot: ProcessSnapshot) -> CodingAgent? {
        missionAgent(foreground: pty?.foregroundProcess(snapshot: snapshot))
    }

    func missionAgent(foreground: ForegroundProcess?) -> CodingAgent? {
        let agent = foreground?.interactiveAgent
        if agent == .claude { return .claude }
        let candidate = deferredAgent?.launch.agent ?? agent
        return candidate.flatMap { $0.receivesMissionMessages ? $0 : nil }
    }
}
