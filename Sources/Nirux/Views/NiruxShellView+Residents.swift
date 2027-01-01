import AppKit

// MARK: - Promote to Agent

/// A task the user keeps (`WorkspaceState.isResident`): its row stays at
/// the top of its space, under the Lead's, with a face. Nothing moves on
/// disk: same folder, branch, pull request, conversation and terminal.
/// Demote to Task lists it among the tasks again.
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

    /// Why it is dimmed, short enough to show whole in ⌘P.
    static let subtaskResidentRefusal = "Its task waits for it: promote that task instead."
    static let subtaskOfAgentRefusal = "Its task, kept as an agent, waits for it."
    static let archivedResidentRefusal = "Archived: unarchive it first."
    static func waitingResidentRefusal(_ state: MergeWait.WaitingState) -> String {
        switch state {
        case .waits: "Not started: it starts once what it waits for merges."
        case .starting: "Starting: it can be kept once it has started."
        case .needsYou: "It didn't start: see why on its row."
        }
    }
    static let notTaskResidentRefusal = "Only a task can become an agent: start one with ⌘N."
    static let goneResidentRefusal = "Its folder is gone: nothing is left to keep."
    static let busyResidentRefusal = "A merge or clean-up of its folder is running."

    /// Nil: nothing to offer (the Lead, a closing one). A workspace whose
    /// folder is gone or that is no task (a main checkout) is refused, and
    /// a sub-task while its task is open, kept or archived as it may be;
    /// its task closed, it is a task like the others.
    func residentOffer(_ workspace: WorkspaceState) -> ResidentOffer? {
        guard !workspace.isClosing, !workspace.isLead else { return nil }
        if workspace.isResident { return .demote }
        if workspace.isThreadOnly { return nil }
        if let path = Self.worktreeCleanupPath(forCwd: workspace.cwd), worktreeCleanupsInFlight.contains(path.comparablePath) {
            return .refused(Self.busyResidentRefusal)
        }
        // What unarchiving wouldn't change comes first.
        if let waiting = workspace.waitingStart?.waitingState { return .refused(Self.waitingResidentRefusal(waiting)) }
        guard FileManager.default.fileExists(atPath: workspace.cwd) else { return .refused(Self.goneResidentRefusal) }
        guard Self.isTask(workspace) else { return .refused(Self.notTaskResidentRefusal) }
        if isSubtask(workspace) {
            let ofKept = workspaces.contains { $0.id == workspace.parentWorkspaceID && $0.isResident }
            return .refused(ofKept ? Self.subtaskOfAgentRefusal : Self.subtaskResidentRefusal)
        }
        return workspace.isInactive ? .refused(Self.archivedResidentRefusal) : .promote
    }

    func demoteResident(_ task: WorkspaceState) {
        guard residentOffer(task) == .demote else { return }
        let (wake, watch, last, character, name) = (task.wake, task.watch, task.last, task.character, Self.bannerName(of: task))
        let asking = task.asking
        // Its Allows, both ways: the demote drops them (`settleTalks`), Undo gives them back.
        let allows = (own: task.mayAsk, by: Set(workspaces.filter { $0.mayAsk.contains(task.id) }.map(\.id)))
        let place = workspaces.firstIndex { $0 === task }.flatMap { workspaceStore.siblingGroup(of: $0)?.position }
        setResident(task, false)
        if settleTalks(now: Date().timeIntervalSince1970) { checkAgentWakes() }
        let dropped = (wake.map { " · its wake on \(AgentWake.stamp($0.at, timeZone: .current)) is dropped" } ?? "")
            + (watch == nil ? "" : " · it stops keeping an eye")
            + (asking.map { " · its question to “\(answererName(of: $0))” is dropped" } ?? "")
        presentUndo("“\(name)” is a task again" + dropped) { [weak self, weak task] in
            guard let self else { return }
            if let task, self.keepAgain(task, wake: wake, watch: watch, last: last, character: character, place: place) {
                task.mayAsk = allows.own
                for asker in self.workspaces where allows.by.contains(asker.id) { asker.mayAsk.insert(task.id) }
                self.saveState()
                // Kept again, its Claude still waits on the question: told it went.
                if let asking {
                    task.message = .talk(.outcome(asking, .withdrawn), at: Date().timeIntervalSince1970, agentUUID: asking.agentUUID)
                    self.saveState()
                    self.checkAgentWakes()
                }
                return
            }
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
              workspaceStore.setResident(at: index, true, as: character) else { return false }
        if let place, let kept = workspaces.firstIndex(where: { $0 === task }) { workspaceStore.moveWorkspace(at: kept, toPosition: place) }
        (task.wake, task.watch, task.last) = (wake, watch, last)
        saveState()
        updateSidebar()
        return true
    }

    /// Its name as a banner says it: a long one cut, so what follows it shows.
    static func bannerName(of task: WorkspaceState) -> String { NiruxURLRequest.displaySafe(task.title, limit: 40) }

    static func nothingUndone(_ name: String) -> String { "“\(name)” changed meanwhile. Nothing was undone." }

    /// Space Memory on its folder: the notes its Claude keeps there (in a
    /// repository, every task's of it), where the user corrects or deletes
    /// them, beside the space brief's rules and the folder's own
    /// instructions.
    func showWhatItKnows(_ agent: WorkspaceState) {
        guard residentOffer(agent) == .demote else { return showToast("“\(agent.title)” isn’t kept as an agent any more.") }
        showProjectMemory(of: agent)
    }

    func setResident(_ task: WorkspaceState, _ isResident: Bool, as picked: AgentCharacter? = nil) {
        guard let index = workspaces.firstIndex(where: { $0 === task }), workspaceStore.setResident(at: index, isResident, as: picked) else { return }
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
            return [knows, watchPaletteAction(task)] + wakePaletteActions(task) + talkPaletteActions(task) + [demote]
        case .refused(let reason)?:
            var refused = PaletteAction(
                icon: residentPaletteIcon(task), title: Self.promoteToAgentTitle, subtitle: reason, shortcut: nil
            ) { [weak self] in self?.showToast(reason) }
            refused.isDimmed = true
            return [refused]
        case nil:
            return []
        }
    }
}
