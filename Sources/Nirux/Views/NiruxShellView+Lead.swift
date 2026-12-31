import AppKit

// MARK: - The Lead (docs/design/spaces.md, "The Lead")

/// One optional Lead per space: a workspace pinned at the top of the space,
/// in its default repository's main checkout, with its agent and the space's
/// Board. The user talks to it; it starts tasks and follows them. Its
/// tools are scoped to the Lead workspace (`NIRUX_LEAD=1` in its
/// shells, see `WorkspaceState.isLead`), and its tasks are Missions whatever
/// the Mission handoffs setting (`Mission.reportsToLead`). A Lead started
/// again is a new parent: the earlier tasks' questions come to the user.
extension NiruxShellView {
    static let leadTitle = "Lead"

    /// Any space but General, which takes what no other space claims.
    static func spaceCanHaveLead(_ spaceID: String) -> Bool {
        spaceID != WorkspaceProfile.defaultID
    }

    /// The space's Lead, unless it is closing.
    func leadWorkspace(inSpace spaceID: String) -> WorkspaceState? {
        workspaceStore.leadWorkspace(inSpace: spaceID)
    }

    /// "Start a Lead" (New Space…, Space Settings › Lead, ⌃⌘L): its
    /// workspace opens on top of the space and takes the focus, its agent
    /// started, the Board beside it unless the space shows its Board in
    /// another workspace (one Board per space). One Lead per space: a space
    /// that has one focuses it. `startsAgent` false: its column waits for
    /// the caller's launch. Its space's team turns on.
    func startLead(spaceID: String, startsAgent: Bool = true) {
        guard Self.spaceCanHaveLead(spaceID), profiles.contains(where: { $0.id == spaceID }) else { return }
        if let lead = leadWorkspace(inSpace: spaceID) { return focusLead(lead) }
        if !hasTeam(inSpace: spaceID) { changeSpaceDefaults(spaceID: spaceID) { $0.team = nil } }
        // A file it can't write keeps the team off: no Lead the menus would hide.
        guard hasTeam(inSpace: spaceID) else { return }
        let defaults = SpaceDefaultsStore.defaults(forSpace: spaceID)
        addWorkspace(
            title: Self.leadTitle,
            cwd: defaultFolder(forSpace: spaceID),
            agent: startsAgent ? defaults.preferredLeadAgent : nil,
            agentModel: startsAgent ? defaults.leadModel(for: defaults.preferredLeadAgent) : nil,
            profileID: spaceID,
            // Names its Claude session "Lead · <space>" (see SessionName).
            worktreeBranch: Self.leadTitle,
            isLead: true
        )
        if let lead = leadWorkspace(inSpace: spaceID), projectBoardLocation(projectID: spaceID) == nil {
            // Not `openProjectBoard`: a space without board settings would
            // open Space Settings › Board over the Lead and take its
            // keyboard. The Board asks for them when the user clicks it.
            let board = makeProjectBoard(projectID: spaceID, offersSettings: false)
            lead.addProjectBoardColumn(board)
            // The agent keeps the keyboard; the Board sits to its right.
            lead.focusedIndex = 0
            relayout(animated: false)
            updateSidebar()
            focusActiveTerminal(in: window)
            board.reload()
        }
        saveState()
        refreshSpaceSettingsLead()
    }

    /// Turning the Lead off closes its workspace, asking first when an agent
    /// runs there, as Close Workspace does: nothing else closes it. The
    /// tasks it followed stay; their questions come to the user once their
    /// parent is gone. `closed`: once no Lead is left, at once if none is.
    func stopLead(spaceID: String, then closed: @escaping @MainActor () -> Void = {}) {
        guard let lead = leadWorkspace(inSpace: spaceID),
              let index = workspaces.firstIndex(where: { $0 === lead })
        else { return closed() }
        requestCloseWorkspace(at: index, turningLeadOff: true, then: closed)
        refreshSpaceSettingsLead()
    }

    static let leadStaysText = "The Lead stays open. Restart it from the Space menu, or turn it off in Space Settings › Lead."

    /// A close aimed at the Lead or its agent column: it stays until the
    /// user turns it off, from here too.
    func refuseClosingLead(_ lead: WorkspaceState) {
        presentBanner(Self.leadStaysText, actions: [ActionBanner.Action(title: SidebarView.turnOffLeadTitle) { [weak self] _ in
            self?.dismissBanner()
            self?.stopLead(spaceID: lead.profileID)
        }])
    }

    static let restartLeadTitle = "Restart Lead…"

    /// The first prompt of a restarted Lead.
    nonisolated static let leadRestartPrompt = "[Nirux] You were restarted in a fresh conversation. Call list_tasks: "
        + "Nirux kept the tasks, their questions to you and their results."

    /// A restarted or relaunched Lead's first prompt; a fresh conversation's
    /// may carry a handover after it.
    nonisolated static func isLeadRestart(prompt: String?, agent: CodingAgent) -> Bool {
        prompt?.hasPrefix(leadRestartPrompt(for: agent)) == true || prompt == leadRelaunchPrompt(for: agent)
            || prompt?.hasPrefix(leadPromotionPrompt) == true
    }

    nonisolated static func leadRestartPrompt(for agent: CodingAgent) -> String {
        agent == .agy ? "You were restarted in a fresh conversation. " + agyLeadPrompt : leadRestartPrompt
    }

    nonisolated static let agyLeadPrompt = """
        You are the Lead of this Nirux space. When the Nirux MCP tools are available, read list_tasks first. \
        Use start_task to start tasks, tell to follow up, reply to answer questions, ask_user for decisions \
        you cannot settle, and queue_merge for ready PRs. Inspect queues with merge_queue_status. With Lead auto-start enabled, \
        use stop_merge_queue to stop a local queue and replace: true on queue_merge when the user asks to replace the Board selection. \
        If the tools are unavailable, answer \
        Mission questions with "$NIRUX_CLI_PATH" --mission reply and ask the user to manage tasks in Nirux. \
        Keep to this space. Never edit this checkout, merge a pull request, or remove a worktree or branch.
        """

    /// Restart Lead, once the user confirms: its current agent ends, and a new
    /// conversation starts in its column as a new Lead's does, with the
    /// space's launch options now. The same agent UUID keeps it its tasks'
    /// Mission parent.
    func requestRestartLead(spaceID: String, agent: CodingAgent? = nil, handover: [String] = [], stillApplies: () -> Bool = { true }) {
        guard let lead = leadWorkspace(inSpace: spaceID) else { return }
        guard lead.leadTerminal?.isRestartingShell != true else { return showToast("The Lead is restarting.") }
        let space = profiles.first { $0.id == spaceID }?.name ?? spaceID
        let snapshot = ProcessSnapshot()
        let pty = lead.leadTerminal?.pty
        let foreground = pty?.foregroundProcess(snapshot: snapshot)
        let live = lead.leadTerminal?.liveAgent(snapshot: snapshot)
        let defaults = SpaceDefaultsStore.defaults(forSpace: spaceID)
        let running = pty?.runningAgent(snapshot: snapshot)
        let initial = agent ?? running.flatMap { CodingAgent.leadAgents.contains($0) ? $0 : nil } ?? defaults.preferredLeadAgent
        let agents = CodingAgent.leadAgents
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        for agent in agents {
            let mode: String? = switch agent {
            case .claude: Self.claudeLaunchMode(for: lead).displayName
            case .codex: Self.codexLaunchMode(for: lead).displayName
            case .agy: Self.agyLaunchMode(for: lead).displayName
            default: nil
            }
            let suffix = mode.map { " — " + $0.components(separatedBy: " (")[0] } ?? ""
            picker.addItem(withTitle: agent.productName + suffix)
        }
        if let index = agents.firstIndex(of: initial) { picker.selectItem(at: index) }
        picker.sizeToFit()
        picker.setAccessibilityLabel("Agent for this restart")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restart the Lead of “\(space)”?"
        alert.informativeText = Self.leadRestartDetails(
            agent: live,
            otherProgram: foreground.flatMap { $0.interactiveAgent == nil && $0.instance.pid != pty?.shellPID ? $0.name : nil },
            hasDraft: pty?.hasPromptDraft == true
        ).joined(separator: "\n")
        alert.accessoryView = picker
        guard confirmDestructiveClose(alert, confirmTitle: "Restart Lead"), leadWorkspace(inSpace: spaceID) === lead,
              stillApplies(), let selected = agents[safe: picker.indexOfSelectedItem] else { return }
        restartLead(lead, agent: selected, handover: handover)
    }

    static func leadRestartDetails(agent: WorkspaceClosePolicy.LiveAgent?, otherProgram: String? = nil, hasDraft: Bool = false) -> [String] {
        var details = [
            "The current session ends. Choose the agent for the new conversation.",
            "Nirux keeps the tasks, their questions, the rules and the brief. "
                + "This conversation stays in Session History."
        ]
        if let warning = leadTurnWarning(agent) { details.append(warning) }
        if let otherProgram { details.append("\(otherProgram) runs in its terminal: it ends too.") }
        if hasDraft { details.append("The draft in its prompt is lost.") }
        return details
    }

    static func leadTurnWarning(_ agent: WorkspaceClosePolicy.LiveAgent?) -> String? {
        guard let agent else { return nil }
        return switch agent.status {
        case .working: "\(agent.agent.name) is working: its turn stops."
        case .needsAttention: "\(agent.agent.name) is waiting for you: that goes unanswered."
        default: nil
        }
    }

    /// `handover`: lines after a fresh conversation's restart prompt.
    /// `resumePrompt`: a resumed conversation's, in place of the relaunch's.
    /// `focus`: the Lead comes to the front, as for the user's restart.
    /// `launched`: whether its new agent started.
    func restartLead(
        _ lead: WorkspaceState, agent: CodingAgent, resuming sessionID: String? = nil, resumePrompt: String? = nil,
        handover: [String] = [], focus: Bool = true,
        launched: @escaping (Bool) -> Void = { _ in }
    ) {
        let file = agent == .claude ? claudeSpaceSettingsFile(for: lead) : nil
        if agent == .claude, sessionID != nil, file == nil, currentLeadOptions(in: lead).safety != nil {
            launched(false)
            return showToast("Couldn’t prepare the space’s safety settings. The Lead is still running.", tone: .error)
        }
        // A resumed conversation keeps the model it ran.
        let model = sessionID == nil ? SpaceDefaultsStore.defaults(forSpace: lead.profileID).leadModel(for: agent) : nil
        guard let launch = Self.launch(of: agent, resume: sessionID.map(AgentResumeTarget.session), model: model, in: lead) else {
            return launched(false)
        }
        let command = freshAgentCommand(
            launch, in: lead, launchDirectory: lead.leadTerminal?.launchDirectory.flatMap(Self.existingDirectory) ?? lead.cwd, worktreeBranch: Self.leadTitle,
            handoverPrompt: sessionID == nil
                ? ([Self.leadRestartPrompt(for: agent)] + handover).joined(separator: "\n")
                : resumePrompt ?? Self.leadRelaunchPrompt(for: agent),
            settingsFiles: file.map { [lead.profileID: $0] } ?? [:]
        )
        defer {
            if focus { focusLead(lead) }
            updateSidebar()
            scheduleMetadataRefresh()
        }
        guard let column = lead.leadTerminal else {
            // Its agent column closed before a Lead kept it: a new one, with
            // the agent UUID its tasks report to.
            let reportedTo = MissionStore.shared.missions.filter { $0.parentWorkspaceID == lead.id && $0.status == .active }
                .max { $0.createdAt < $1.createdAt }?.parentAgentUUID
            lead.addColumn(agentUUID: lead.leadAgentUUID ?? reportedTo ?? UUID().uuidString)
            guard let column = lead.columns[safe: lead.focusedIndex] else { return launched(false) }
            lead.leadAgentUUID = column.agentUUID
            column.handedClaudeSessionID = agent == .claude ? sessionID : nil
            relayout(animated: false)
            column.recordLeadSafety(file: file)
            sideEffects.launchAgent(column, command, agent, nil, sessionID: launch.sessionID)
            return launched(true)
        }
        if !column.isAwaitingResume, let pty = column.pty, pty.shellPID == nil, !pty.hasExited {
            launched(false)
            return showToast("The Lead is starting: restart it in a moment.")
        }
        if let sessionID {
            guard !column.isRestartingShell, column.relaunchingLeadSessionID == nil, column.launchDirectory != nil,
                  canRelaunchLeadSession(sessionID, agent: agent, in: column) else { return launched(false) }
            column.relaunchingLeadSessionID = sessionID
        }
        column.handedClaudeSessionID = agent == .claude ? sessionID : nil
        refreshLaunch(of: column, in: lead)
        let started = { [weak column] (started: Bool) -> Bool in
            if !started { column?.handedClaudeSessionID = nil }
            launched(started)
            return started
        }
        sideEffects.restartTerminal(column, command) { [weak self, weak lead, weak column] stillRunning in
            defer { column?.relaunchingLeadSessionID = nil }
            // Turned off meanwhile: nothing starts in its column.
            guard let self, let lead, let column, self.leadWorkspace(inSpace: lead.profileID) === lead, column === lead.leadTerminal else {
                return started(false)
            }
            guard stillRunning.isEmpty else {
                self.showToast(
                    "The Lead’s previous session didn’t stop within \(Int(Self.exitTimeout)) s (\(stillRunning.joined(separator: ", "))): "
                        + "nothing was launched. Once it stops, choose Restart Lead again.",
                    tone: .error
                )
                return started(false)
            }
            if let sessionID {
                guard self.canRelaunchLeadSession(sessionID, agent: agent, in: column) else { return started(false) }
                self.prepareSessionResume(launch, in: column)
            }
            column.recordLeadSafety(file: file)
            return started(true)
        }
    }

    /// ⌃⌘L: the active space's Lead, its agent focused; a space without
    /// one starts it.
    func focusOrStartLead() {
        guard Self.spaceCanHaveLead(activeProfileID), hasTeam(inSpace: activeProfileID) else { return }
        if let lead = leadWorkspace(inSpace: activeProfileID) {
            focusLead(lead)
        } else {
            startLead(spaceID: activeProfileID)
        }
    }

    /// The Lead's workspace, on its agent column.
    func focusLead(_ lead: WorkspaceState) {
        let column = lead.columns.firstIndex { $0 === lead.leadTerminal }
        focusWorkspace(id: lead.id, column: column)
    }

    // MARK: - Space Settings › Lead

    func spaceSettingsLeadModel(for space: WorkspaceProfile) -> SpaceSettingsLeadPane.Model {
        let lead = leadWorkspace(inSpace: space.id)
        let defaults = SpaceDefaultsStore(spaceID: space.id)?.load()
        let rights = mergeRights(inSpace: space.id)
        return SpaceSettingsLeadPane.Model(
            spaceName: space.name,
            isGeneral: !Self.spaceCanHaveLead(space.id),
            team: defaults?.defaults.hasTeam ?? true,
            hasLead: lead != nil,
            place: leadPlace(in: space, leadFolder: lead?.cwd),
            startsTasks: leadStartsTasksWithoutAsking(spaceID: space.id),
            startsMergeQueue: rights.contains(.leadStartsQueue),
            startsMergeQueueWithoutLocalReview: rights.contains(.leadSkipsLocalReview),
            tasksQueuePullRequests: rights.contains(.tasksQueue),
            uncountedRights: defaults.flatMap { uncountedRights(in: $0.defaults, ofSpace: space.id) },
            rightStates: rightEnds(inSpace: space.id).merging(endedRights(inSpace: space.id)) { $1 }
                .compactMapValues { MergeRule.state(until: $0, at: sideEffects.wallNow()) },
            agent: defaults?.defaults.preferredLeadAgent ?? .claude,
            dailyPass: defaults?.defaults.dailyPassIsOn ?? false,
            dailyPassHour: defaults?.defaults.dailyPassHour ?? DailyPass.defaultHour,
            reviewChecklist: defaults?.defaults.reviewChecklistIsOn ?? false,
            groupsResults: defaults?.defaults.groupsResults ?? false,
            freshStart: defaults?.defaults.leadStartsFreshWhenCold ?? false,
            dayPlan: defaults?.defaults.plansTheDay ?? false,
            lastPass: lastDailyPassText(inSpace: space.id),
            canChangeDefaults: defaults?.isWritable ?? false
        )
    }

    /// "Starts tasks without asking", saved in the space's defaults.json
    /// (on is the default, so it writes nothing).
    func setLeadStartsTasks(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.leadStartsTasks = on ? nil : false }
        refreshSpaceSettingsLead()
    }

    /// "Review checklist", as "Starts tasks without asking".
    func setReviewChecklist(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.reviewChecklist = on ? nil : false }
        refreshSpaceSettingsLead()
    }

    /// "Group task results", as "Starts tasks without asking".
    func setLeadGroupsResults(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.leadGroupsResults = on ? nil : false }
        refreshSpaceSettingsLead()
        // Off, what waited goes now.
        if !on { typeMissionMessages() }
    }

    /// "Fresh start after an idle hour", as "Starts tasks without asking".
    func setLeadFreshStart(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.leadFreshStart = on ? nil : false }
        refreshSpaceSettingsLead()
    }

    /// "Day plan (preview)": off is the default, so off writes nothing.
    func setDayPlan(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.dayPlan = on ? true : nil }
        refreshSpaceSettingsLead()
        updateSidebar()
    }

    /// Saves `change` to the space's defaults.json at once, and records the merge rights it gives, until `ends` or for good:
    /// only a click of the user's may give one. An unreadable
    /// file is replaced (set aside first) even when nothing changes: what
    /// it held reads as unset until then. What stopped the save, which a
    /// toast says too.
    @discardableResult
    func changeSpaceDefaults(
        spaceID: String, until ends: [MergeRight: Date] = [:], _ change: (inout SpaceDefaults) -> Void
    ) -> SpaceDefaultsStore.SaveError? {
        guard let store = SpaceDefaultsStore(spaceID: spaceID) else { return .couldNotWrite("The space’s folder can’t be named.") }
        let loaded = store.load(), shown = counted(loaded.defaults, inSpace: spaceID), shownEnds = givenRights?.given(inSpace: spaceID) ?? [:]
        var defaults = shown
        change(&defaults)
        let isOn = { (right: MergeRight) in defaults[keyPath: right.key] == true }
        let changed = MergeRight.allCases.filter { right in
            defaults[keyPath: right.key] != shown[keyPath: right.key] || isOn(right) && ends[right].map { $0 != shownEnds[right] } == true
        }
        let gives = changed.contains(where: isOn)
        // Any other change may be an agent's, with nobody there to answer the Keychain. Unread, the record loses later what
        // the file loses now.
        let read = Result { try rightsRecord(mayAsk: gives) }, record = try? read.get(), now = sideEffects.wallNow()
        let counts = counted(loaded.defaults, inSpace: spaceID).mergeRights
        let known = givenRights?.given(inSpace: spaceID) ?? [:], before = known.filter { counts.contains($0.key) || $0.value <= now }
        let given = before.filter { !changed.contains($0.key) || $0.value <= now }
            .merging(changed.compactMap { right in
                // Undone, it is over again, as it was.
                (isOn(right) ? ends[right] ?? .distantFuture : ends[right].flatMap { $0 <= now ? $0 : nil }).map { (right, $0) }
            }) { $1 }
        /// What stands if it can't be written: nothing given, and what was taken back stays out.
        var left = known.merging(given, uniquingKeysWith: min).filter { right, _ in
            known[right] != nil && (before[right] == nil || given[right] != nil)
        }
        // A right this change leaves alone stays as the file has it.
        for right in MergeRight.allCases where !changed.contains(right) { defaults[keyPath: right.key] = loaded.defaults[keyPath: right.key] }
        var problem: SpaceDefaultsStore.SaveError?
        if loaded.isWritable, record != nil || gives {
            do {
                try keepRights(read.get().setting(given, inSpace: spaceID))
            } catch {
                let refused = given.filter { $0.value > before[$0.key] ?? .distantPast }.keys
                for right in refused { defaults[keyPath: right.key] = loaded.defaults[keyPath: right.key] }
                // The Keychain has the later end, which would hold again at the next launch.
                for (right, end) in left where end > now && end != known[right] {
                    left[right] = nil
                    defaults[keyPath: right.key] = nil
                }
                if refused.isEmpty {
                    showToast("The right to merge is off, but the Keychain still has it: \(error.localizedDescription)", tone: .error)
                } else {
                    let said = SpaceDefaultsStore.SaveError.couldNotWrite("the Keychain refused the right you gave: \(error.localizedDescription)")
                    showToast(said.message, tone: .error)
                    problem = said
                }
                if let record { try? keepRights(record.setting(left, inSpace: spaceID)) }
            }
        }
        if defaults != loaded.defaults || loaded.status == .unreadable,
           case .failure(let error) = store.save(defaults, replacing: loaded) {
            showToast(error.message, tone: .error)
            problem = error
            if loaded.isWritable, let record { try? keepRights(record.setting(left, inSpace: spaceID)) }
        }
        leadWorkspace(inSpace: spaceID)?.leadOptionsCache = nil
        // The Defaults tab shows the file as it is now, under the variables
        // being typed.
        if let settings = spaceSettings, settings.spaceID == spaceID {
            let saved = store.load()
            if settings.defaults.hasUnsavedRows { settings.defaults.rebase(on: saved) } else { settings.defaults.show(saved) }
        }
        return problem
    }

    /// Whether the space's Lead starts tasks itself. A defaults.json Nirux
    /// can't read asks first: off is the safe side (`SpaceDefaults.switches`).
    func leadStartsTasksWithoutAsking(spaceID: String) -> Bool {
        SpaceDefaultsStore(spaceID: spaceID)?.load().defaults.leadStartsTasksWithoutAsking ?? false
    }

    /// Where the running Lead works (`leadFolder`), else where a new one
    /// would start (`defaultFolder(forSpace:)`).
    private func leadPlace(in space: WorkspaceProfile, leadFolder: String?) -> SpaceSettingsLeadPane.Place {
        let firstRepository = space.anchors.first { anchor in
            if case .gitRepository = anchor.kind { return anchor.folder != nil }
            return false
        }?.name
        func place(of anchor: SpaceAnchor) -> SpaceSettingsLeadPane.Place {
            if case .gitRepository = anchor.kind { return .repository(anchor.name) }
            return .folder(anchor.name, repository: firstRepository)
        }
        let start = defaultFolderAnchor(forSpace: space.id)
        guard let leadFolder else { return start.map(place(of:)) ?? .home }
        let standardized = { (path: String) in URL(fileURLWithPath: path).standardizedFileURL.path }
        if let anchor = space.anchors.first(where: { $0.folder.map(standardized) == standardized(leadFolder) }) {
            return place(of: anchor)
        }
        if standardized(leadFolder) == standardized(sideEffects.homeDirectory()), start == nil { return .home }
        let repository = start.flatMap { anchor -> String? in
            if case .gitRepository = anchor.kind { return anchor.name }
            return nil
        }
        return .elsewhere(path: leadFolder, repository: repository)
    }

    /// The Lead tab again, after the Lead started or closed.
    func refreshSpaceSettingsLead() {
        guard let settings = spaceSettings, let space = profiles.first(where: { $0.id == settings.spaceID }) else { return }
        let model = spaceSettingsLeadModel(for: space)
        if model != settings.lead.model { settings.lead.update(model) }
    }
}

extension WorkspaceState {
    func runsRestartedLead(_ process: ForegroundProcess) -> Bool {
        guard isLead, let agent = process.interactiveAgent, agent.receivesMissionMessages else { return false }
        return NiruxShellView.isLeadRestart(prompt: process.arguments.last, agent: agent)
    }

    /// A Lead's agent column, by its agent UUID.
    var leadTerminal: ColumnState? {
        guard isLead, let leadAgentUUID else { return nil }
        return columns.first { $0.agentUUID == leadAgentUUID && !$0.isClosing }
    }
}
