import AppKit

// MARK: - Squads (docs/design/squads.md)

/// A squad is a task several agents hold: a column each, their thread beside
/// them. What they say reaches the others' prompts as a Mission's messages do.
extension NiruxShellView {
    // MARK: Start

    /// create_squad: its arguments checked, a task starts for it.
    func createSquad(_ arguments: [String: Any], in space: WorkspaceProfile, parent: NewTask.MissionParent, answer: @escaping LeadAnswer) {
        var task = SquadTools.taskArguments(arguments)
        let first = SquadTools.seats(arguments)[0]
        task["agent"] = first.agent?.rawValue
        task["model"] = first.model
        checkModels(of: SquadTools.seats(arguments), inSpace: space.id) { [weak self] problem in
            guard let self else { return }
            if let problem { return answer(problem + " Nothing was started.", true) }
            self.leadStartTask(
                task, selection: TaskAgentSelection(agent: first.agent ?? self.defaultSquadAgent(forSpace: space.id), model: first.model),
                in: space, parent: parent, answer: answer
            )
        }
    }

    /// The space's agent for tasks, or Claude Code when that one can't be in a squad.
    func defaultSquadAgent(forSpace spaceID: String) -> CodingAgent {
        let agent = defaultTaskAgent(forSpace: spaceID)
        return SquadTools.agents.contains(agent) ? agent : .claude
    }

    private func checkModels(of seats: [SquadSeat], inSpace spaceID: String, then: @escaping @MainActor (_ problem: String?) -> Void) {
        let selections = seats.compactMap { seat in
            seat.model.map { TaskAgentSelection(agent: seat.agent ?? defaultSquadAgent(forSpace: spaceID), model: $0) }
        }
        guard !selections.isEmpty else { return then(nil) }
        let validate = sideEffects.validateTaskAgent
        let environment = SpaceDefaultsStore.defaults(forSpace: spaceID).effectiveEnvironment
        Task { @MainActor in
            do {
                try await Task.detached { for selection in selections { _ = try validate(selection, environment) } }.value
                then(nil)
            } catch { then(error.localizedDescription) }
        }
    }

    /// The squad of `seats` in `workspace`, a task just opened: the first in its column, one more for each other.
    func openSquad(_ seats: [SquadSeat], in workspace: WorkspaceState, handover: String?, worktreeBranch: String?, setupScript: URL?) {
        for _ in seats.dropFirst() { workspace.addColumn(cwd: workspace.cwd) }
        workspace.squad = Squad(
            shares: workspace.title,
            seats: zip(seats, workspace.columns).map { (name: $0.name, role: $0.role, agentUUID: $1.agentUUID ?? "") }
        )
        wireThread(of: workspace)
        let width = squadColumnWidth(in: workspace)
        for column in workspace.columns { column.widthFraction = width }
        workspace.focusedIndex = 0
        workspace.isThreadFocused = true
        relayout(animated: false)
        // Its agents' tools are read from it.
        saveState()
        for (seat, column) in zip(seats, workspace.columns) {
            launch(seat, in: column, of: workspace, handover: handover, worktreeBranch: worktreeBranch,
                   setupScript: column === workspace.columns.first ? setupScript : nil)
        }
        if workspace === activeWorkspace { focusActiveTerminal(in: window) }
    }

    /// Wide enough to read a terminal, the next one showing.
    private func squadColumnWidth(in workspace: WorkspaceState) -> CGFloat {
        min(0.9, max(0.5, 660 / max(1, workspace.rowWidth(in: workspaceViewportSize.width))))
    }

    private func launch(
        _ seat: SquadSeat, in column: ColumnState, of workspace: WorkspaceState, handover: String?, worktreeBranch: String?, setupScript: URL? = nil
    ) {
        let agent = seat.agent ?? defaultSquadAgent(forSpace: workspace.profileID)
        guard let squad = workspace.squad, let member = column.agentUUID.flatMap({ squad.member($0) }),
              let launch = Self.launch(of: agent, resume: nil, model: seat.model, in: workspace) else { return }
        let command = freshAgentCommand(
            launch, in: workspace, column: column, launchDirectory: workspace.cwd,
            worktreeBranch: worktreeBranch.map { "\($0) \(member.name)" }, handoverPrompt: squad.brief(for: member, handover: handover)
        )
        sideEffects.launchAgent(column, command, agent, setupScript.map { setupCommand($0, in: workspace, then: nil) })
    }

    /// One more agent, in a column at the end of the row.
    func addToSquad(_ seat: SquadSeat, in workspace: WorkspaceState) {
        guard workspace.squad != nil, !workspace.isClosing else { return }
        workspace.focusedIndex = max(workspace.rowCount - 1, 0)
        let known = Set(workspace.columns.map(\.id))
        workspace.addColumn(cwd: workspace.cwd)
        guard let column = workspace.columns.first(where: { !known.contains($0.id) }), let agentUUID = column.agentUUID else { return }
        column.widthFraction = squadColumnWidth(in: workspace)
        workspace.squad?.join(name: seat.name, role: seat.role, agentUUID: agentUUID)
        relayout(animated: true)
        saveState()
        launch(seat, in: column, of: workspace, handover: nil, worktreeBranch: workspace.gitBranch)
        updateSidebar()
        focusActiveTerminal(in: window)
    }

    // MARK: Sheets

    static let newSquadTitle = "New Squad…"

    /// New Squad…, empty or as an agent proposes it (`askedBy`).
    func showNewSquadSheet(
        shares: String = "", brief: String = "", seats: [SquadSeat] = SquadTools.suggested, spaceID: String? = nil, repositoryKey: String? = nil,
        withoutRepository: Bool = false, askedBy: NewTask.MissionParent? = nil
    ) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        guard let space = profiles.first(where: { $0.id == spaceID ?? activeProfileID }) else { return }
        let repositories = newTaskRepositories(of: space)
        let key = repositoryKey ?? space.anchors.defaultAnchor.map(space.anchors.canonical)?.key
        let sheet = NewSquadSheet(
            .init(shares: shares, brief: brief, seats: seats,
                  repository: withoutRepository ? nil : repositories.first { $0.key == key } ?? repositories.first),
            repositories: repositories, defaultAgent: defaultSquadAgent(forSpace: space.id)
        )
        sheet.onCreate = { [weak self] in self?.startSquad($0, inSpace: space.id, askedBy: askedBy) }
        window.beginSheet(sheet)
        sheet.makeFirstResponder(shares.isEmpty ? sheet.shares : sheet.brief)
    }

    func startSquad(_ choice: NewSquadSheet.Choice, inSpace spaceID: String, askedBy: NewTask.MissionParent? = nil) {
        let anchors = profiles.first { $0.id == spaceID }?.anchors ?? []
        Self.readNewTaskInfo(
            spaceID: spaceID, folder: choice.repository?.folder, anchors: anchors, stateDirectory: Persistence.stateDirectory
        ) { [weak self] info in
            guard let self else { return }
            let first = choice.seats[0]
            self.startAgentTask(
                choice.brief, options: .init(title: choice.shares, squad: choice.seats), templateName: nil, info: info,
                selection: TaskAgentSelection(agent: first.agent ?? self.defaultSquadAgent(forSpace: spaceID), model: first.model),
                spaceID: spaceID, parent: nil, folder: self.newTaskFolder(named: choice.shares, in: choice.repository, info: info),
                repository: choice.repository, configure: { $0.askedBy = askedBy }
            ) { [weak self] text, isError in
                if isError { self?.presentProblem("“\(choice.shares)” didn’t start", text) }
            }
        }
    }

    func showAddAgentSheet(in workspace: WorkspaceState) {
        guard let window, window.attachedSheet == nil, let squad = workspace.squad else { return NSSound.beep() }
        guard squad.present.count < Squad.sizes.upperBound else {
            return showToast("A squad has at most \(Squad.sizes.upperBound) agents")
        }
        let sheet = SquadAgentSheet(squad: squad, defaultAgent: defaultSquadAgent(forSpace: workspace.profileID))
        sheet.onAdd = { [weak self, weak workspace] seat in workspace.map { self?.addToSquad(seat, in: $0) } }
        window.beginSheet(sheet)
        sheet.makeFirstResponder(sheet.row.name)
    }

    // MARK: Talk

    /// say, by the agent of `agentUUID`'s column.
    func say(_ arguments: [String: Any], from agentUUID: String, in workspace: WorkspaceState, answer: LeadAnswer) {
        guard workspace.squad != nil else { return answer("You are in no squad. Nothing was said.", true) }
        do throws(Squad.Refusal) {
            try workspace.squad?.say(
                arguments["text"] as? String ?? "", from: agentUUID, to: arguments["to"] as? String ?? "",
                isYesNo: arguments["yes_or_no"] as? Bool ?? false, at: sideEffects.wallNow().timeIntervalSince1970
            )
        } catch {
            return answer(error.message + " Nothing was said.", true)
        }
        let waits = workspace.squad?.isHeld == true && workspace.squad?.messages.last?.to != .user
        answer(waits ? "Said. The others get it once the user lets the squad go on: end your turn." : "Said.", false)
        squadTalked(in: workspace)
    }

    func sayToSquad(_ text: String, in workspace: WorkspaceState) {
        workspace.squad?.sayAsUser(text, at: sideEffects.wallNow().timeIntervalSince1970)
        squadTalked(in: workspace)
    }

    /// What was said last is on its row, saved, and on its way.
    private func squadTalked(in workspace: WorkspaceState) {
        guard let squad = workspace.squad, let last = squad.messages.last else { return }
        if !workspace.lastSummaryIsManual {
            workspace.lastSummary = "\(last.from == .user ? "You" : squad.name(last.from)): \(AgentText.clean(last.text, maxLength: 100) ?? "")"
            workspace.lastSummaryIsStatus = true
        }
        workspace.lastActivityAt = last.at
        typeMissionMessages()
        saveState()
        updateSidebar()
    }

    /// What was said to an agent waits for its prompt as a notice does, one at a time.
    func queueSquadMail() {
        let waiting = Set(pendingLeadNotices.map(\.id))
        for workspace in workspaces where workspace.squad != nil && !workspace.isClosing {
            workspace.squad?.noteTaken(waiting: waiting)
            let mails = workspace.squad?.send(at: sideEffects.wallNow().timeIntervalSince1970) { UUID().uuidString } ?? []
            pendingLeadNotices += mails.map { Self.notice($0.mail, $0.text, to: $0.agentUUID, in: workspace) }
        }
    }

    /// After a relaunch: what was on its way still is.
    func sendSquadMailAgain(in workspace: WorkspaceState) {
        guard let squad = workspace.squad else { return }
        pendingLeadNotices += squad.present.compactMap { member in
            member.mail.map { Self.notice($0, squad.text(of: $0, for: member), to: member.agentUUID, in: workspace) }
        }
    }

    private static func notice(_ mail: Squad.Mail, _ text: String, to agentUUID: String, in workspace: WorkspaceState) -> LeadNotice {
        LeadNotice(id: mail.id, workspaceID: workspace.id, agentUUID: agentUUID, text: text, queuedAt: mail.sentAt, lifetime: .infinity)
    }

    // MARK: The user

    /// What a squad waits on the user for: a question of one of its agents, or their word to go on.
    func squadQuestion(in workspace: WorkspaceState) -> (column: ColumnState, question: SidebarMissionQuestion)? {
        guard !workspace.isClosing, let squad = workspace.squad, let last = squad.openQuestion ?? (squad.hasTalkedLong ? squad.messages.last : nil),
              case .member(let name) = last.from,
              let column = workspace.columns.first(where: { $0.agentUUID == squad.member(named: name)?.agentUUID }) ?? workspace.columns.first
        else { return nil }
        let asks = squad.openQuestion != nil
        return (column, SidebarMissionQuestion(
            questionID: "squad \(workspace.id) \(last.number)", parentTitle: squad.shares,
            text: asks ? last.text : "\(Squad.longestTalk) messages without you: may they go on?",
            handOff: .squad(asks ? "\(name) asks for the squad." : "Your squad waits for you."), askedAt: last.at,
            kind: asks && !last.isYesNo ? nil : .decision, recommendation: asks ? (last.isYesNo ? "Yes" : nil) : "Go on"
        ))
    }

    /// The user's `reply` to a squad's question, nil for its recommendation; nil when `questionID` is no squad's.
    func answerSquad(_ questionID: String, reply: String?) -> Bool? {
        guard questionID.hasPrefix("squad ") else { return nil }
        guard let workspace = workspaces.first(where: { squadQuestion(in: $0)?.question.questionID == questionID }) else {
            showToast("That question was already answered")
            return false
        }
        if let reply = reply ?? (workspace.squad?.openQuestion == nil ? nil : "Yes.") {
            sayToSquad(reply, in: workspace)
        } else {
            letSquadGoOn(workspace)
        }
        return true
    }

    func letSquadGoOn(_ workspace: WorkspaceState) {
        workspace.squad?.goOn()
        typeMissionMessages()
        saveState()
        updateSidebar()
    }

    // MARK: Thread

    func wireThread(of workspace: WorkspaceState) {
        guard let thread = workspace.thread else { return }
        thread.onOpen = { [weak self, weak workspace] agentUUID in
            guard let index = workspace?.columns.firstIndex(where: { $0.agentUUID == agentUUID && !$0.isClosing }) else { return }
            self?.focusColumnByIndex(index)
        }
        thread.onSay = { [weak self, weak workspace] text in workspace.map { self?.sayToSquad(text, in: $0) } }
        thread.onGoOn = { [weak self, weak workspace] in workspace.map { self?.letSquadGoOn($0) } }
        thread.onPause = { [weak self, weak workspace] in
            workspace?.squad?.pause()
            self?.saveState()
        }
        thread.onFocus = { [weak self, weak workspace] in
            if let workspace, workspace === self?.activeWorkspace { self?.focusThread() }
        }
        thread.onAddAgent = { [weak self, weak workspace] in workspace.map { self?.showAddAgentSheet(in: $0) } }
    }

    func focusThread() {
        guard let workspace = activeWorkspace, workspace.thread != nil, !workspace.isThreadFocused else { return }
        workspace.isThreadFocused = true
        for each in workspaces { applyCardEdges(each, animated: true) }
        focusActiveTerminal(in: window)
    }

    /// Who works, on the faces.
    func showSquadAtWork(in workspace: WorkspaceState, columns: [ColumnInfo]) {
        guard let thread = workspace.thread else { return }
        thread.moves = agentLightsMayMove && workspace === activeWorkspace
        thread.working = Set(columns.filter { $0.agentStatus == .working }.compactMap { workspace.columns[safe: $0.index]?.agentUUID })
    }
}
