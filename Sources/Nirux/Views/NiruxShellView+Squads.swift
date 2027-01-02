import AppKit

// MARK: - Squads (docs/design/squads.md)

/// The thread owns the mail. Each member receives it in its own terminal.
extension NiruxShellView {
    // MARK: Start

    /// create_squad: its arguments checked, a task starts for it.
    func createSquad(
        _ arguments: [String: Any], in space: WorkspaceProfile, parent: NewTask.MissionParent, call: Agreement.Call, answer: @escaping LeadAnswer
    ) {
        let seats = SquadTools.seats(arguments)
        if seats.contains(where: { $0.keptID != nil }) {
            guard let title = LeadTools.string(arguments, "shares"),
                  let shares = AgentText.clean(title, maxLength: LeadTools.maxTaskTitleLength),
                  let brief = LeadTools.string(arguments, "brief"),
                  let squad = keptSquad(seats, shares: shares, brief: brief, inSpace: space.id) else {
                return answer(Self.missingSquadAgent + " Nothing was started.", true)
            }
            guard requestingTerminal(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID)?.workspace.isLead == true,
                  leadStartsTasksWithoutAsking(spaceID: space.id) else {
                return leadProposeTask(
                    brief, options: .init(title: shares, squad: seats), selection: nil, repository: nil, withoutRepository: true,
                    templateName: nil, planLine: nil, in: space, parent: parent, answer: answer
                )
            }
            openKeptSquad(squad, inSpace: space.id, askedBy: parent, activate: false)
            return answer("The squad “\(shares)” is open in the agents’ own terminals. Open “\(shares)” above Tasks for the shared thread. Its \(seats.count) members keep their private terminals.", false)
        }
        checkAgents(of: seats, inSpace: space.id) { [weak self] seats, selection in
            self?.leadStartTask(
                SquadTools.taskArguments(arguments, seats: seats), selection: selection, in: space, parent: parent, call: call, answer: answer
            )
        } refused: { answer($0 + " Nothing was started.", true) }
    }

    /// The squads that agents of `workspace` opened and that still are.
    func openSquads(askedBy workspace: WorkspaceState) -> Int {
        workspaces.filter { $0.squad != nil && !$0.isClosing && !$0.isInactive && $0.taskStart?.askedBy?.workspaceID == workspace.id }.count
    }

    /// The space's agent for tasks, or Claude Code when that one can't be in a squad.
    func defaultSquadAgent(forSpace spaceID: String) -> CodingAgent {
        let agent = defaultTaskAgent(forSpace: spaceID)
        return SquadTools.agents.contains(agent) ? agent : .claude
    }

    /// `seats`, each with its CLI, and its model as that CLI names it; `selection`: the first one's. The space's own agent
    /// may be on the shell's path alone. Antigravity needs a checked CLI and MCP setup even as the default.
    private func checkAgents(
        of seats: [SquadSeat], inSpace spaceID: String,
        then: @escaping @MainActor (_ seats: [SquadSeat], _ selection: TaskAgentSelection) -> Void, refused: @escaping @MainActor (String) -> Void
    ) {
        let own = TaskAgentSelection(agent: defaultTaskAgent(forSpace: spaceID)), agent = defaultSquadAgent(forSpace: spaceID)
        let selections = seats.map { TaskAgentSelection(agent: $0.agent ?? agent, model: $0.model) }
        let validate = sideEffects.validateTaskAgent
        let environment = SpaceDefaultsStore.defaults(forSpace: spaceID).effectiveEnvironment
        let needsAgy = selections.contains { $0.agent == .agy }
        let agy = needsAgy ? sideEffects.taskExecutable(.agy, environment) : nil
        let home = environment["HOME"] ?? sideEffects.homeDirectory()
        Task { @MainActor in
            do {
                let checked = try await Task.detached {
                    let checked = try selections.map { $0 == own && $0.agent != .agy ? own : try validate($0, environment) }
                    if needsAgy { try AgySquad.check(executable: agy, home: home, environment: environment) }
                    return checked
                }.value
                then(zip(seats, checked).map { SquadSeat(name: $0.name, role: $0.role, agent: $1.agent, model: $1.model) }, checked[0])
            } catch { refused(error.localizedDescription) }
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
        let pending = SpaceSetupScript.pending(in: workspace.id)
        if setupScript != nil { FileManager.default.createFile(atPath: pending.path, contents: nil) }
        for (seat, column) in zip(seats, workspace.columns) {
            let setup = setupScript.map { script in
                column === workspace.columns.first
                    ? SpaceSetupScript.command(setupCommand(script, in: workspace, then: nil), clearing: pending) : SpaceSetupScript.waiting(for: pending)
            }
            launch(seat, in: column, of: workspace, handover: handover, worktreeBranch: worktreeBranch, setup: setup)
        }
        updateSidebar()
        if workspace === activeWorkspace { focusActiveTerminal(in: window) }
        else { announceSquad(workspace) }
    }

    /// Wide enough to read a terminal, the next one showing.
    private func squadColumnWidth(in workspace: WorkspaceState) -> CGFloat {
        min(0.9, max(0.5, 660 / max(1, workspace.rowWidth(in: workspaceViewportSize.width))))
    }

    private func launch(
        _ seat: SquadSeat, in column: ColumnState, of workspace: WorkspaceState, handover: String?, worktreeBranch: String?, setup: String? = nil
    ) {
        let agent = seat.agent ?? defaultSquadAgent(forSpace: workspace.profileID)
        guard let squad = workspace.squad, let member = column.agentUUID.flatMap({ squad.member($0) }),
              let launch = Self.launch(of: agent, resume: nil, model: seat.model, in: workspace) else { return }
        let command = freshAgentCommand(
            launch, in: workspace, column: column, launchDirectory: workspace.cwd,
            worktreeBranch: worktreeBranch.map { "\($0) \(member.name)" }, handoverPrompt: squad.brief(for: member, handover: handover)
        )
        sideEffects.launchAgent(column, command, agent, setup)
    }

    func squadHandover(in workspace: WorkspaceState) -> String? {
        HandoverFile.existing(in: workspace.cwd).first
    }

    /// One more agent, in a column at the end of the row.
    func addToSquad(_ seat: SquadSeat, in workspace: WorkspaceState) {
        guard let squad = workspace.squad, !workspace.isClosing, !workspace.isInactive, !workspace.isThreadOnly,
              squad.present.count < Squad.sizes.upperBound, Squad.problem(withNames: squad.members.map(\.name) + [seat.name]) == nil else { return }
        workspace.focusedIndex = max(workspace.rowCount - 1, 0)
        let known = Set(workspace.columns.map(\.id))
        workspace.addColumn(cwd: workspace.cwd)
        guard let column = workspace.columns.first(where: { !known.contains($0.id) }), let agentUUID = column.agentUUID else { return }
        column.widthFraction = squadColumnWidth(in: workspace)
        workspace.squad?.join(name: seat.name, role: seat.role, agentUUID: agentUUID)
        relayout(animated: true)
        saveState()
        let handover = squadHandover(in: workspace)
        let pending = SpaceSetupScript.pending(in: workspace.id)
        launch(
            seat, in: column, of: workspace, handover: handover, worktreeBranch: workspace.gitBranch,
            setup: FileManager.default.fileExists(atPath: pending.path) ? SpaceSetupScript.waiting(for: pending) : nil
        )
        updateSidebar()
        focusActiveTerminal(in: window)
    }

    // MARK: Sheets

    static let newSquadTitle = "New Squad…"

    /// New Squad…, empty or as an agent proposes it (`askedBy`).
    func showNewSquadSheet(
        shares: String = "", brief: String = "", seats: [SquadSeat] = SquadTools.suggested, spaceID: String? = nil, repositoryKey: String? = nil,
        withoutRepository: Bool = false, askedBy: NewTask.MissionParent? = nil, selection: SquadChoices? = nil
    ) {
        guard let window, window.attachedSheet == nil else { return NSSound.beep() }
        guard let space = profiles.first(where: { $0.id == spaceID ?? activeProfileID }) else { return }
        let repositories = newTaskRepositories(of: space)
        let key = repositoryKey ?? space.anchors.defaultAnchor.map(space.anchors.canonical)?.key
        let requester = askedBy.flatMap { parent in
            workspaces.first { $0.id == parent.workspaceID && $0.profileID == space.id }.map { "\($0.title) · \(parent.agentUUID.prefix(8))" }
        }
        let choices = selection ?? squadChoices(inSpace: space.id)
        let sheet = NewSquadSheet(
            .init(shares: shares, brief: brief, seats: seats,
                  repository: withoutRepository ? nil : repositories.first { $0.key == key } ?? repositories.first),
            repositories: repositories, defaultAgent: defaultSquadAgent(forSpace: space.id), candidates: choices.available,
            requestedBy: requester, unavailable: choices.unavailable, selectingExisting: selection != nil
        )
        sheet.recovery.onCopy = { [weak self] in self?.copySquadResume($0, inSpace: space.id) }
        sheet.onCreate = { [weak self, weak sheet] choice in
            if choice.seats.first?.keptID != nil {
                guard let self, let sheet, sheet.sheetParent != nil, sheet.choice == choice else { return }
                guard selection == nil || self.activeProfileID == space.id else { return sheet.refuse(Self.missingSquadAgent) }
                guard self.canAcceptSquad(from: askedBy, inSpace: space.id) else {
                    return sheet.refuse("The requesting agent can no longer open this squad.")
                }
                guard let squad = self.keptSquad(choice.seats, shares: choice.shares, brief: choice.brief, inSpace: space.id)
                else { return sheet.refuse(Self.missingSquadAgent) }
                self.sidebar.clearSquadSelection()
                sheet.closeSheet()
                self.openKeptSquad(squad, inSpace: space.id, askedBy: askedBy, activate: true)
                return
            }
            self?.checkAgents(of: choice.seats, inSpace: space.id) { seats, selection in
                // Changed while they were checked: the user presses Create again.
                guard let sheet, sheet.sheetParent != nil, sheet.choice == choice else { return }
                guard self?.canAcceptSquad(from: askedBy, inSpace: space.id) == true else {
                    return sheet.refuse("The requesting agent can no longer open this squad.")
                }
                sheet.closeSheet()
                self?.startSquad(choice, seats: seats, selection: selection, inSpace: space.id, askedBy: askedBy)
            } refused: { if sheet?.choice == choice { sheet?.refuse($0) } }
        }
        window.beginSheet(sheet)
        sheet.makeFirstResponder(shares.isEmpty ? sheet.shares : sheet.brief)
    }

    private func canAcceptSquad(from parent: NewTask.MissionParent?, inSpace space: String) -> Bool {
        guard let parent else { return true }
        guard let caller = requestingTerminal(workspaceID: parent.workspaceID, agentUUID: parent.agentUUID),
              caller.workspace.profileID == space, !caller.column.isClosing, !caller.workspace.isInactive,
              !caller.workspace.startedOutsideNirux else { return false }
        let task = caller.workspace
        return task.isLead || (hasTeam(inSpace: space) && !isSubtask(task) && task.squad == nil
            && squadOwner(of: task, agentUUID: parent.agentUUID) == nil
            && openSquads(askedBy: task) + pendingSquadStarts[task.id, default: 0] < SquadTools.maxPerTask)
    }

    private func startSquad(
        _ choice: NewSquadSheet.Choice, seats: [SquadSeat], selection: TaskAgentSelection, inSpace spaceID: String, askedBy: NewTask.MissionParent?
    ) {
        Self.readNewTaskInfo(
            spaceID: spaceID, folder: choice.repository?.folder, anchors: profiles.first { $0.id == spaceID }?.anchors ?? [],
            stateDirectory: Persistence.stateDirectory
        ) { [weak self] info in
            guard let self else { return }
            self.startAgentTask(
                choice.brief, options: .init(title: choice.shares, squad: seats), templateName: nil, info: info, selection: selection,
                spaceID: spaceID, parent: nil, folder: self.newTaskFolder(named: choice.shares, in: choice.repository, info: info),
                repository: choice.repository, configure: { $0.askedBy = askedBy }
            ) { [weak self] text, isError in
                if isError { self?.presentProblem("“\(choice.shares)” didn’t start", text) }
            }
        }
    }

    func showAddAgentSheet(in workspace: WorkspaceState, existing: Bool = false, selecting id: String? = nil) {
        guard let window, window.attachedSheet == nil, let squad = workspace.squad else { return NSSound.beep() }
        guard squad.present.count < Squad.sizes.upperBound else {
            return showToast("A squad has at most \(Squad.sizes.upperBound) agents")
        }
        let space = workspace.profileID
        let choices = existing || workspace.isThreadOnly ? squadChoices(inSpace: space) : nil
        let candidates = choices?.available
        let selected = id.flatMap { id in workspaces.first { $0.id == id && $0.profileID == space && $0.isResident && !$0.isClosing && !$0.isInactive } }
        if id != nil && selected == nil { return showToast(Self.missingSquadAgent) }
        let sheet = SquadAgentSheet(squad: squad, defaultAgent: defaultSquadAgent(forSpace: space), existing: candidates,
                                    unavailable: choices?.unavailable ?? [], selecting: selected.flatMap { choices?.seat(for: $0) })
        sheet.recovery.onCopy = { [weak self] in self?.copySquadResume($0, inSpace: space) }
        sheet.onAdd = { [weak self, weak workspace, weak sheet] seat in
            guard let workspace else { return }
            if seat.keptID != nil {
                guard let sheet, sheet.sheetParent != nil, sheet.seat == seat else { return }
                guard workspace.profileID == space, id == nil || self?.activeProfileID == space,
                      self?.addKeptAgent(seat, in: workspace) == true else { return sheet.refuse(Self.missingSquadAgent) }
                return sheet.closeSheet()
            }
            self?.checkAgents(of: [seat], inSpace: workspace.profileID) { seats, _ in
                guard let sheet, sheet.sheetParent != nil, sheet.seat == seat else { return }
                sheet.closeSheet()
                self?.addToSquad(seats[0], in: workspace)
            } refused: { if sheet?.seat == seat { sheet?.refuse($0) } }
        }
        window.beginSheet(sheet)
        sheet.makeFirstResponder(candidates == nil ? sheet.row.name : sheet.row.agent)
    }

    // MARK: Talk

    /// say, by the agent of `agentUUID`'s column.
    func say(_ arguments: [String: Any], from agentUUID: String, in workspace: WorkspaceState, answer: LeadAnswer) {
        reconcileSquads()
        guard workspace.squad != nil else { return answer("You are in no squad. Nothing was said.", true) }
        do throws(Squad.Refusal) {
            try workspace.squad?.say(
                arguments["text"] as? String ?? "", from: agentUUID, to: arguments["to"] as? String ?? "",
                isYesNo: arguments["yes_or_no"] as? Bool ?? false, at: sideEffects.wallNow().timeIntervalSince1970
            )
        } catch {
            return answer(error.message + " Nothing was said.", true)
        }
        let woken = squadTalked(in: workspace)
        answer(saidAnswer(in: workspace, woken: woken), false)
    }

    /// What became of the message just said, for who said it.
    private func saidAnswer(in workspace: WorkspaceState, woken: [String: RestingRecipient]) -> String {
        guard let squad = workspace.squad, let to = squad.messages.last?.to, to != .user else { return "Said." }
        if squad.isHeld { return "Said. The others get it once the user lets the squad go on: end your turn." }
        guard case .member(let name) = to, let member = squad.member(named: name),
              let column = squadRecipient(member, in: workspace)?.column else { return "Said." }
        if let resting = woken[member.agentUUID] { return Self.restingText(resting, title: name) + "Said." }
        let runs = column.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.interactiveAgent != nil
        return runs ? "Said." : "Said. \(name) isn’t running now: it gets it once it is."
    }

    /// False, and why on screen, when `text` is too long to reach a prompt whole.
    @discardableResult
    func sayToSquad(_ text: String, answering asker: Squad.Party? = nil, expecting target: Squad.DraftTarget? = nil, in workspace: WorkspaceState) -> Bool {
        reconcileSquads()
        guard !workspace.isClosing, !workspace.isInactive else { return false }
        guard text.unicodeScalars.count <= Squad.maxUserTextLength else {
            showToast("A message holds at most \(Squad.maxUserTextLength) characters")
            return false
        }
        guard workspace.squad?.sayAsUser(text, answering: asker, expecting: target, at: sideEffects.wallNow().timeIntervalSince1970) == true else {
            if let target, workspace.squad?.draftTarget(for: text) != target {
                showToast("Recipient changed. Check the draft before sending.")
            } else {
                showToast("Type a message first")
            }
            return false
        }
        if let squad = workspace.squad {
            let agentUUID = if case .member(let name)? = squad.messages.last?.to { squad.member(named: name)?.agentUUID } else { String?.none }
            noteUserWords(toAgent: agentUUID, in: workspace)
        }
        squadTalked(in: workspace)
        return true
    }

    /// What was said last is on its row, saved, and on its way; the members it woke who rested since Nirux restarted.
    @discardableResult
    private func squadTalked(in workspace: WorkspaceState) -> [String: RestingRecipient] {
        guard let squad = workspace.squad, let last = squad.messages.last else { return [:] }
        if !workspace.lastSummaryIsManual {
            workspace.lastSummary = "\(last.from == .user ? "You" : squad.name(last.from)): \(AgentText.clean(last.text, maxLength: 100) ?? "")"
            workspace.lastSummaryIsStatus = true
        }
        workspace.lastActivityAt = last.at
        return carrySquadMail(in: workspace)
    }

    /// Now, waking who rests and asking again a Codex that refused.
    @discardableResult
    func carrySquadMail(in workspace: WorkspaceState) -> [String: RestingRecipient] {
        for notice in pendingLeadNotices where notice.squadID == workspace.id { missionWaits.tries[notice.waitID] = nil }
        typeMissionMessages()
        let woken = (workspace.squad?.expecting ?? []).reduce(into: [String: RestingRecipient]()) { woken, agentUUID in
            guard let member = workspace.squad?.member(agentUUID), let target = squadRecipient(member, in: workspace),
                  !cloudHolds(target.workspace), !workerIsReserved(target.workspace.id, worker: member.agentUUID),
                  target.column.deferredAgent != nil,
                  matchesSquadConversation(member, column: target.column, foreground: nil) else { return }
            woken[agentUUID] = resumeResting(target.column, in: target.workspace)
        }
        saveState()
        updateSidebar()
        return woken
    }

    /// Read, and saved at once: a relaunch sends again what still waits.
    func noteTaken(_ notice: LeadNotice) {
        noteAskTold(notice)
        guard notice.isFromUser || notice.squadID != nil,
              let workspace = workspaces.first(where: { $0.id == (notice.squadID ?? notice.workspaceID) }) else { return }
        workspace.wordsToGive.removeAll { $0.id == notice.id }
        workspace.squad?.noteTaken { $0 == notice.id }
        saveState()
    }

    /// What was said to an agent waits for its prompt as a notice does, one at a time.
    func queueSquadMail() {
        reconcileSquads()
        for workspace in workspaces where workspace.squad != nil && !workspace.isClosing && !workspace.isInactive {
            let mails = workspace.squad?.send(at: sideEffects.wallNow().timeIntervalSince1970) { UUID().uuidString } ?? []
            pendingLeadNotices += mails.map { Self.notice($0.mail, $0.text, to: $0.agentUUID, in: workspace) }
        }
    }

    /// After a relaunch: what was on its way still is.
    func sendSquadMailAgain(in workspace: WorkspaceState) {
        guard let squad = workspace.squad else { return }
        let queued = Set(pendingLeadNotices.map(\.id)).union(missionWaits.typing)
        pendingLeadNotices += squad.present.compactMap { member in
            member.mail.flatMap { queued.contains($0.id) ? nil : $0 }.map { Self.notice($0, squad.text(of: $0, for: member), to: member.agentUUID, in: workspace) }
        }
    }

    private static func notice(_ mail: Squad.Mail, _ text: String, to agentUUID: String, in workspace: WorkspaceState) -> LeadNotice {
        let member = workspace.squad?.member(agentUUID)
        let session = member?.boundConversation
        return LeadNotice(id: mail.id, workspaceID: member?.kept?.workspaceID ?? workspace.id, agentUUID: agentUUID, text: text,
                          queuedAt: mail.sentAt, forSessionID: session?.cli == .claude ? session?.id : nil,
                          lifetime: .infinity, squadID: workspace.id)
    }

    /// Re-targets pending Squad mail notices for `memberUUID` after an authorized conversation rebind,
    /// withdrawing any stale session-scoped mailbox letters without dropping or duplicating pending mail.
    func refreshSquadNoticesAfterRebind(memberUUID: String, in owner: WorkspaceState) {
        guard let squad = owner.squad, let member = squad.member(memberUUID) else { return }
        let places = MissionWaitHook.mailbox.places()
        let nextSession = member.boundConversation?.cli == .claude ? member.boundConversation?.id : nil
        for index in pendingLeadNotices.indices {
            let existing = pendingLeadNotices[index]
            guard existing.squadID == owner.id, existing.agentUUID == memberUUID else { continue }
            withdrawLetter(existing.waitID, at: places[existing.waitID])
            missionWaits.tries[existing.waitID] = nil
            pendingLeadNotices[index] = LeadNotice(
                id: existing.id, workspaceID: existing.workspaceID, agentUUID: existing.agentUUID,
                text: existing.text, queuedAt: existing.queuedAt, forSessionID: nextSession,
                lifetime: existing.lifetime, isFromUser: existing.isFromUser, squadID: existing.squadID
            )
        }
        sendSquadMailAgain(in: owner)
        carrySquadMail(in: owner)
    }

    // MARK: The user

    /// What a squad waits on the user for: a question of one of its agents, or their word to go on.
    func squadQuestion(in workspace: WorkspaceState) -> (column: ColumnState, question: SidebarMissionQuestion)? {
        guard !workspace.isClosing, !workspace.isInactive, let squad = workspace.squad, let (last, asks) = squad.waitForUser, case .member(let name) = last.from,
              let column = workspace.columns.first(where: { $0.agentUUID == squad.member(named: name)?.agentUUID }) ?? workspace.columns.first
        else { return nil }
        let isDismissed = asks && squad.isQuestionDismissed
        return (column, SidebarMissionQuestion(
            questionID: Self.squadQuestionID(last, asks: asks, in: workspace), parentTitle: squad.shares,
            text: asks ? last.text : "\(Squad.longestTalk) messages without you: may they go on?",
            handOff: isDismissed ? nil : .squad(asks ? "\(name) asks for the squad." : "Your squad waits for you."),
            isDismissed: isDismissed, askedAt: last.at,
            kind: asks && !last.isYesNo ? nil : .decision, recommendation: asks ? (last.isYesNo ? "Yes" : nil) : "Go on"
        ))
    }

    private static func squadQuestionID(_ message: Squad.Message, asks: Bool, in workspace: WorkspaceState) -> String {
        "squad \(workspace.id) \(asks ? "asks" : "waits") \(message.number)"
    }

    /// The squad that waits on the user for `questionID`, shown or put aside, and who asks it; no asker for their word to go on.
    func squadWait(_ questionID: String) -> (workspace: WorkspaceState, asker: Squad.Party?)? {
        for workspace in workspaces where !workspace.isClosing && !workspace.isInactive {
            if let squad = workspace.squad, let asked = squad.openQuestion, Self.squadQuestionID(asked, asks: true, in: workspace) == questionID {
                return (workspace, asked.from)
            }
            if squadQuestion(in: workspace)?.question.questionID == questionID { return (workspace, nil) }
        }
        return nil
    }

    /// The user's `reply` to a squad's question, nil for its recommendation; nil when `questionID` is no squad's.
    func answerSquad(_ questionID: String, reply: String?) -> Bool? {
        guard questionID.hasPrefix("squad ") else { return nil }
        guard let (workspace, asker) = squadWait(questionID) else {
            showToast("That question was already answered")
            return false
        }
        guard let words = reply ?? asker.map({ _ in "Yes." }) else {
            letSquadGoOn(workspace)
            return true
        }
        return sayToSquad(words, answering: asker, in: workspace)
    }

    func letSquadGoOn(_ workspace: WorkspaceState) {
        workspace.squad?.goOn()
        carrySquadMail(in: workspace)
    }

    // MARK: Thread

    func wireThread(of workspace: WorkspaceState) {
        guard let thread = workspace.thread else { return }
        thread.onOpen = { [weak self, weak workspace] agentUUID in
            if let workspace { self?.openSquadDestination(workspace.id, member: agentUUID) }
        }
        thread.onSay = { [weak self, weak workspace] text, asker, target in
            workspace.flatMap { self?.sayToSquad(text, answering: asker, expecting: target, in: $0) } ?? false
        }
        thread.onGoOn = { [weak self, weak workspace] in workspace.map { self?.letSquadGoOn($0) } }
        thread.onPause = { [weak self, weak workspace] in
            workspace?.squad?.pause()
            self?.updateSidebar()
            // Takes back what a hook was about to get.
            self?.typeMissionMessages()
            self?.saveState()
        }
        thread.onFocus = { [weak self, weak workspace] in
            if let workspace, workspace === self?.activeWorkspace { self?.focusThread() }
        }
        thread.onAddAgent = { [weak self, weak workspace] existing in
            if let workspace { self?.showAddAgentSheet(in: workspace, existing: existing) }
        }
        thread.onRemove = { [weak self, weak workspace] agentUUID in
            if let workspace { self?.removeKeptAgent(agentUUID, from: workspace) }
        }
    }

    func focusThread() {
        guard let workspace = activeWorkspace, workspace.thread != nil, !workspace.isThreadFocused else { return }
        workspace.isThreadFocused = true
        updateSidebar()
        for each in workspaces { applyCardEdges(each, animated: true) }
        focusActiveTerminal(in: window)
    }
}
