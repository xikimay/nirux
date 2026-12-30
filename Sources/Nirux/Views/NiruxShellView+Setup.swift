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

    /// `read_setup` (SetupReport).
    func readSetup(_ request: LeadChannel.Request, answer: @escaping LeadAnswer) {
        guard let caller = requestingTerminal(workspaceID: request.workspaceID, agentUUID: request.agentUUID)?.workspace,
              let space = profiles.first(where: { $0.id == caller.profileID }) else {
            return answer("Only an agent Nirux started can read its setup.", true)
        }
        guard !caller.startedOutsideNirux else {
            return answer("This workspace was opened by a link from outside Nirux: its agents can't read the setup.", true)
        }
        let hasLead = leadWorkspace(inSpace: space.id) != nil
        let keptAgents = workspaces.filter { $0.profileID == space.id && $0.isResident && !$0.isClosing && !$0.isInactive }.map(\.title)
        let checklist = currentOnboardingChecklist()
        Self.offMain({
            let defaults = SpaceDefaultsStore(spaceID: space.id)?.load()
            let board = BoardConfigStore(spaceID: space.id).map { BoardSections.read($0, anchors: space.anchors) }
            return SetupReport(
                space: space.name, spaceID: space.id,
                repositories: BoardSections.repositoryAnchors(space.anchors).map(\.name), checklist: checklist,
                settings: Persistence.load()?.settings ?? PersistedSettings(), defaults: defaults?.defaults ?? SpaceDefaults(),
                defaultsProblem: defaults?.problem, boardProblem: board.flatMap { $0.loaded.isWritable ? nil : $0.loaded.queueStartProblems.first },
                hasLead: hasLead, keptAgents: keptAgents,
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
}
