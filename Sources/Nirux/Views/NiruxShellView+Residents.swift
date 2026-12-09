import AppKit

// MARK: - Promote to Agent

/// A task without a repository the user keeps (`WorkspaceState.isResident`):
/// its row stays at the top of its space, under the Lead's, with a face.
/// Nothing moves on disk: same folder, conversation and terminal. Demote to
/// Task lists it among the tasks again.
extension NiruxShellView {
    static let promoteToAgentTitle = "Promote to Agent…"
    static let demoteToTaskTitle = "Demote to Task"
    static let whatItKnowsTitle = "What It Knows…"

    /// What a row's menu and ⌘P offer about keeping a task as an agent.
    enum ResidentOffer: Equatable {
        case promote
        /// Shown dimmed, with why.
        case refused(String)
        case demote
    }

    static let subtaskResidentRefusal = "A sub-task can’t become an agent: its task waits for it. Promote its task instead."
    static let subtaskOfAgentRefusal = "A sub-task can’t become an agent: its task, kept as an agent, waits for it."

    /// Nil: nothing to offer (the Lead, a task in a repository, an archived
    /// or closing one). A sub-task is refused while its task is open, kept or
    /// archived as it may be; its task closed, it is a task like the others.
    func residentOffer(_ workspace: WorkspaceState) -> ResidentOffer? {
        guard !workspace.isClosing, !workspace.isInactive else { return nil }
        if workspace.isResident { return .demote }
        guard !workspace.isLead, workspace.isFolderTask else { return nil }
        guard isSubtask(workspace) else { return .promote }
        let ofKept = workspaces.contains { $0.id == workspace.parentWorkspaceID && $0.isResident }
        return .refused(ofKept ? Self.subtaskOfAgentRefusal : Self.subtaskResidentRefusal)
    }

    /// Promote to Agent, once the user confirms.
    func requestResidentPromotion(of task: WorkspaceState) {
        guard residentOffer(task) == .promote else { return }
        let space = profiles.first { $0.id == task.profileID }?.name ?? task.profileID
        let alert = NSAlert()
        alert.messageText = "Keep “\(task.title)” as an agent?"
        alert.informativeText = "Its row stays at the top of “\(space)”, apart from the tasks. It is never archived; only you close it or move it to another space. "
            + "Same folder, same conversation, same terminal. Demote to Task undoes it."
        alert.addButton(withTitle: "Promote to Agent")
        alert.addButton(withTitle: "Cancel")
        guard runModal(alert) == .alertFirstButtonReturn else { return }
        // Read again: the task may have closed or moved under the modal.
        guard residentOffer(task) == .promote else { return showToast("“\(task.title)” changed meanwhile. Nothing was promoted.") }
        setResident(task, true)
    }

    func demoteResident(_ task: WorkspaceState) {
        guard residentOffer(task) == .demote else { return }
        let (wake, watch, last, character, name) = (task.wake, task.watch, task.last, task.character, Self.bannerName(of: task))
        let place = workspaces.firstIndex { $0 === task }.flatMap { workspaceStore.siblingGroup(of: $0)?.position }
        setResident(task, false)
        let dropped = (wake.map { " · its wake on \(AgentWake.stamp($0.at, timeZone: .current)) is dropped" } ?? "")
            + (watch == nil ? "" : " · it stops keeping an eye")
        presentUndo("“\(name)” is a task again" + dropped) { [weak self, weak task] in
            guard let self else { return }
            if let task, self.keepAgain(task, wake: wake, watch: watch, last: last, character: character, place: place) { return }
            self.showToast(Self.nothingUndone(name))
        }
    }

    /// Demote to Task undone: kept as it was, with its wake, its watch and its last, its place
    /// among the agents (the tasks' order took it meanwhile), and its
    /// character unless an agent of its space took it since. False when
    /// it can't be kept anymore (closed, archived, a sub-task by now).
    private func keepAgain(
        _ task: WorkspaceState, wake: AgentWake?, watch: AgentWake?, last: AgentLast?, character: AgentCharacter?, place: Int?
    ) -> Bool {
        guard residentOffer(task) == .promote, let index = workspaces.firstIndex(where: { $0 === task }),
              workspaceStore.setResident(at: index, true) else { return false }
        if let place, let kept = workspaces.firstIndex(where: { $0 === task }) { workspaceStore.moveWorkspace(at: kept, toPosition: place) }
        (task.wake, task.watch, task.last) = (wake, watch, last)
        let taken = workspaces.filter { $0 !== task && $0.profileID == task.profileID }.compactMap(\.character)
        if let character, !taken.contains(character) { task.character = character }
        saveState()
        updateSidebar()
        return true
    }

    /// Its name as a banner says it: a long one cut, so what follows it shows.
    static func bannerName(of task: WorkspaceState) -> String { NiruxURLRequest.displaySafe(task.title, limit: 40) }

    static func nothingUndone(_ name: String) -> String { "“\(name)” changed meanwhile. Nothing was undone." }

    /// Space Memory on its folder: the notes its Claude keeps there, where
    /// the user corrects or deletes them, beside the space brief's rules
    /// and the folder's own instructions.
    func showWhatItKnows(_ agent: WorkspaceState) {
        guard residentOffer(agent) == .demote else { return showToast("“\(agent.title)” isn’t kept as an agent any more.") }
        showProjectMemory(of: agent)
    }

    private func setResident(_ task: WorkspaceState, _ isResident: Bool) {
        guard let index = workspaces.firstIndex(where: { $0 === task }), workspaceStore.setResident(at: index, isResident) else { return }
        saveState()
        updateSidebar()
    }

    /// The kept agents' names now, by workspace: their sessions go by it.
    func keptAgentNames() -> [String: String] {
        Dictionary(workspaces.filter(\.isResident).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    /// A session's title, a kept agent's by its name now, as its row in
    /// Session History says it.
    func sessionTitle(of record: AgentSessionRecord) -> String {
        let agent = record.workspaceID.flatMap { id in workspaces.first { $0.id == id && $0.isResident } }
        return SessionHistory.title(of: record, agentName: agent?.title)
    }

    /// The space's kept agents: its history lists their sessions of other
    /// spaces too.
    func keptAgents(inSpace spaceID: String) -> Set<String> {
        Set(workspaces.filter { $0.isResident && $0.profileID == spaceID }.map(\.id))
    }

    /// The agent's character: its own, or the one the task would draw.
    private func residentPaletteIcon(_ task: WorkspaceState) -> PaletteIcon {
        .image(GlassFigure.agent(task.character ?? workspaceStore.drawnCharacter(of: task)).image(side: 16))
    }

    /// A kept agent's command: ⌘P finds it on "agent" too.
    static func agentPaletteAction(icon: PaletteIcon, title: String, subtitle: String, action: @escaping () -> Void) -> PaletteAction {
        PaletteAction(
            icon: icon, title: title, subtitle: subtitle, shortcut: nil,
            ranking: PaletteRanking.Candidate(title: title, keys: [subtitle, "agent"]), action: action
        )
    }

    /// ⌘P's Promote to Agent… or Demote to Task, for the task on screen.
    func residentPaletteActions() -> [PaletteAction] {
        guard let task = activeWorkspace else { return [] }
        switch residentOffer(task) {
        case .promote?:
            return [PaletteAction(
                icon: residentPaletteIcon(task), title: Self.promoteToAgentTitle,
                subtitle: "Keep “\(task.title)” at the top of the space", shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.requestResidentPromotion(of: task)
            }]
        case .demote?:
            let knows = Self.agentPaletteAction(
                icon: .symbol(Theme.Symbol.projectMemory), title: Self.whatItKnowsTitle,
                subtitle: "Read, correct or delete the notes of “\(task.title)”"
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.showWhatItKnows(task)
            }
            let demote = Self.agentPaletteAction(
                icon: residentPaletteIcon(task), title: Self.demoteToTaskTitle,
                subtitle: "List “\(task.title)” among the tasks again"
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.demoteResident(task)
            }
            return [knows, watchPaletteAction(task)] + wakePaletteActions(task) + [demote]
        case .refused?, nil:
            return []
        }
    }
}
