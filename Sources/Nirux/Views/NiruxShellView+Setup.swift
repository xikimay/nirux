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
        let open = workspaces.filter { $0.profileID == space.id && !$0.isClosing }
        let (hasLead, keptAgents) = (open.contains(where: \.isLead), open.filter(\.isResident).map(\.title))
        let checklist = currentOnboardingChecklist()
        Self.offMain({
            let board = BoardConfigStore(spaceID: space.id).map { BoardSections.read($0, anchors: space.anchors) }
            return SetupReport(
                space: space.name, isGeneral: space.id == WorkspaceProfile.defaultID,
                repositories: BoardSections.repositoryAnchors(space.anchors).map(\.name), checklist: checklist,
                settings: Persistence.load()?.settings ?? PersistedSettings(), defaults: SpaceDefaultsStore.defaults(forSpace: space.id),
                hasLead: hasLead, keptAgents: keptAgents,
                queues: board.map { loaded, sections in
                    sections.map { .init(repository: $0.name ?? $0.config?.repository, problem: loaded.view(for: $0.slot).queueStartProblems.first) }
                } ?? [],
                hasRules: SpaceBrief.briefURL(spaceID: space.id).flatMap { SpaceBrief.readBrief(at: $0) }.flatMap(SpaceBrief.body(of:)) != nil
            ).text
        }) { answer($0, false) }
    }
}
