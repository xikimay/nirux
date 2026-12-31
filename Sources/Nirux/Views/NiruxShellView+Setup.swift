import Foundation
import NiruxCore

extension NiruxShellView {
    /// "Set Up Nirux", for the space on screen, with its agent for new tasks,
    /// else one this Mac has; without any, Getting Started, which installs one.
    func setUpNirux() {
        let defaults = SpaceDefaultsStore.defaults(forSpace: activeProfileID)
        let usual = agentForNewTasks(defaults)
        // The space's choice, or its plan limit's: taken as it is, since the locator misses an agent
        // only the shell's startup files find.
        let isChosen = defaults.agent != nil || usual != defaults.taskAgent
        let snapshot = ProcessSnapshot()
        let agents = sideEffects.installedAgents(sideEffects.homeDirectory()).found
            + workspaces.flatMap(\.columns).compactMap { $0.runningOrDeferredAgent(snapshot: snapshot) }.filter(\.isLaunchable)
        guard let agent = isChosen || agents.contains(usual) ? usual : agents.first else { return showOnboardingChecklist() }
        setUpNirux(with: agent, inSpace: activeProfileID)
    }

    /// `TaskSuggestion.setUpNirux` in a workspace of its own, in `folder`, else
    /// the space's. Pressed again, goes back to it while its agent starts, runs
    /// or waits to resume; renamed, it is a task like another.
    func setUpNirux(with agent: CodingAgent, inSpace spaceID: String, folder: String? = nil, snapshot: ProcessSnapshot = ProcessSnapshot()) {
        let setUp = TaskSuggestion.setUpNirux
        // Not one a link named so: read_setup refuses it.
        for session in workspaces where !session.isClosing && !session.startedOutsideNirux
            && session.profileID == spaceID && session.title == setUp.title {
            guard let index = session.columns.firstIndex(where: {
                !$0.isClosing && (snapshot.isEmpty || ($0.runningOrDeferredAgent(snapshot: snapshot) ?? $0.startingAgent) != nil)
            }) else { continue }
            openWorkspace(id: session.id)
            return focusColumnByIndex(index)
        }
        addWorkspace(title: setUp.title, cwd: folder, profileID: spaceID)
        guard let workspace = activeWorkspace, let column = workspace.columns[safe: workspace.focusedIndex],
              let launch = Self.launch(of: agent, resume: nil, in: workspace) else { return }
        let command = freshAgentCommand(
            launch, in: workspace, column: column, launchDirectory: workspace.cwd, worktreeBranch: nil, handoverPrompt: setUp.description
        )
        sideEffects.launchAgent(column, command, agent, nil)
        saveState()
    }

    /// Whose agent may read and change the setup, told why not otherwise.
    func setupCaller(_ request: LeadChannel.Request, answer: LeadAnswer) -> (workspace: WorkspaceState, space: WorkspaceProfile)? {
        guard let caller = requestingTerminal(workspaceID: request.workspaceID, agentUUID: request.agentUUID)?.workspace,
              let space = profiles.first(where: { $0.id == caller.profileID }) else {
            answer("Only an agent Nirux started can use its setup.", true)
            return nil
        }
        guard !caller.startedOutsideNirux else {
            answer("This workspace was opened by a link from outside Nirux: its agents can't use the setup.", true)
            return nil
        }
        return (caller, space)
    }

    /// `read_setup` (SetupReport).
    func readSetup(_ request: LeadChannel.Request, answer: @escaping LeadAnswer) {
        guard setupCaller(request, answer: answer) != nil else { return }
        withSetupPhone(again: true) { shell in
            guard let (_, space) = shell.setupCaller(request, answer: answer) else { return }
            shell.reportSetup(of: space, answer: answer)
        }
    }

    private func reportSetup(of space: WorkspaceProfile, answer: @escaping LeadAnswer) {
        let hasLead = leadWorkspace(inSpace: space.id) != nil
        let keptAgents = workspaces.filter { $0.profileID == space.id && $0.isResident && !$0.isClosing && !$0.isInactive }.map(\.title)
        let checklist = currentOnboardingChecklist()
        let defaults = SpaceDefaultsStore(spaceID: space.id)?.load(), counted = self.counted(defaults?.defaults ?? SpaceDefaults(), inSpace: space.id)
        let uncountedRights = defaults.flatMap { self.uncountedRights(in: $0.defaults, ofSpace: space.id) }, rightEnds = rightEnds(inSpace: space.id)
        let asked = (try? askBook(ofSpace: space.id))?.shown.map(\.ask).filter { $0.subject.kind == SetupAsk.kind }
            .flatMap { SetupAsk($0, inSpace: space.id).titles(inSpace: space.id) } ?? []
        // Not answered in time, what it said before may be over.
        let phone = setupPhone.isReading ? PhoneSetup(step: setupPhone.found.step) : setupPhone.found, shares = cloudShares(ofSpace: space.id)
        Self.offMain({
            let board = BoardConfigStore(spaceID: space.id).map { BoardSections.read($0, anchors: space.anchors) }
            return SetupReport(
                space: space.name, spaceID: space.id,
                repositories: BoardSections.repositoryAnchors(space.anchors).map(\.name), checklist: checklist,
                settings: Persistence.load()?.settings ?? PersistedSettings(), defaults: counted,
                defaultsProblem: defaults?.problem, uncountedRights: uncountedRights, rightEnds: rightEnds, asked: asked,
                boardProblem: board.flatMap { $0.loaded.isWritable ? nil : $0.loaded.queueStartProblems.first },
                hasLead: hasLead, phone: phone, shares: shares, keptAgents: keptAgents,
                queues: board.map { loaded, sections in
                    sections.map { section in
                        let own = loaded.view(for: section.slot)
                        return .init(
                            repository: section.name ?? section.config?.repository, problem: own.queueStartProblems.first,
                            trainProblem: own.queueSettings.flatMap { MergeQueue.Confirmation.unavailability(of: .train, settings: $0) }
                        )
                    }
                } ?? [],
                hasRules: SpaceBrief.briefURL(spaceID: space.id).flatMap { SpaceBrief.readBrief(at: $0) }.flatMap(SpaceBrief.body(of:)) != nil
            ).text
        }) { answer($0, false) }
    }

    private func cloudShares(ofSpace spaceID: String) -> [CloudShare] {
        guard let server = Self.currentCloudServer() else { return [] }
        let values = setupValues(ofSpace: spaceID), canShareLead = Self.spaceCanHaveLead(spaceID)
        return CloudShare.all(
            values, isLeadCardOn: canShareLead ? values.space.cloudLeadProfileID == CloudPresence.leadID(spaceID: spaceID, server: server) : nil,
            isLeadThreadOn: canShareLead ? cloudJournalCenter.leads.consents[spaceID]?.server == server : nil
        )
    }
}
