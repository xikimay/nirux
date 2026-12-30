import Foundation

extension NiruxShellView {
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
