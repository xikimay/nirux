import AppKit

// MARK: - Promote to Agent

/// A task without a repository the user keeps (`WorkspaceState.isResident`):
/// its row stays at the top of its space, under the Lead's, with a face.
/// Nothing moves on disk: same folder, conversation and terminal. Demote to
/// Task lists it among the tasks again.
extension NiruxShellView {
    static let promoteToAgentTitle = "Promote to Agent…"
    static let demoteToTaskTitle = "Demote to Task"

    /// What a row's menu and ⌘P offer about keeping a task as an agent.
    enum ResidentOffer: Equatable {
        case promote
        /// Shown dimmed, with why.
        case refused(String)
        case demote
    }

    static let subtaskResidentRefusal = "A sub-task can’t become an agent: its task waits for it. Promote its task instead."

    /// Nil: nothing to offer (the Lead, a task in a repository, an archived
    /// or closing one). Refused while the row is listed under its task: once
    /// that task is closed or kept itself, it is a task like the others.
    func residentOffer(_ workspace: WorkspaceState) -> ResidentOffer? {
        guard !workspace.isClosing, !workspace.isInactive else { return nil }
        if workspace.isResident { return .demote }
        guard !workspace.isLead, workspace.isFolderTask, let index = workspaces.firstIndex(where: { $0 === workspace }) else { return nil }
        return workspaceStore.activeParents(in: workspace.profileID)[index] == nil ? .promote : .refused(Self.subtaskResidentRefusal)
    }

    /// Promote to Agent, once the user confirms.
    func requestResidentPromotion(of task: WorkspaceState) {
        guard residentOffer(task) == .promote else { return }
        let space = profiles.first { $0.id == task.profileID }?.name ?? task.profileID
        let alert = NSAlert()
        alert.messageText = "Keep “\(task.title)” as an agent?"
        alert.informativeText = "Its row stays at the top of “\(space)”, apart from the tasks: nothing archives or closes it but you. "
            + "Same folder, same conversation, same terminal. Demote to Task undoes it."
        alert.addButton(withTitle: "Promote to Agent")
        alert.addButton(withTitle: "Cancel")
        guard runModal(alert) == .alertFirstButtonReturn else { return }
        // Read again: the task may have closed or moved under the modal.
        guard residentOffer(task) == .promote else { return }
        setResident(task, true)
    }

    func demoteResident(_ task: WorkspaceState) {
        guard residentOffer(task) == .demote else { return }
        setResident(task, false)
    }

    private func setResident(_ task: WorkspaceState, _ isResident: Bool) {
        guard let index = workspaces.firstIndex(where: { $0 === task }), workspaceStore.setResident(at: index, isResident) else { return }
        saveState()
        updateSidebar()
    }

    /// The face, grey, as the palette's symbols are.
    private static var residentPaletteIcon: PaletteIcon { .image(StateIcon(.idle).image(size: 16, face: true)) }

    /// ⌘P's Promote to Agent… or Demote to Task, for the task on screen.
    func residentPaletteActions() -> [PaletteAction] {
        guard let task = activeWorkspace else { return [] }
        switch residentOffer(task) {
        case .promote?:
            return [PaletteAction(
                icon: Self.residentPaletteIcon, title: Self.promoteToAgentTitle,
                subtitle: "Keep “\(task.title)” at the top of the space, under the Lead", shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.requestResidentPromotion(of: task)
            }]
        case .demote?:
            return [PaletteAction(
                icon: Self.residentPaletteIcon, title: Self.demoteToTaskTitle,
                subtitle: "List “\(task.title)” among the tasks again", shortcut: nil
            ) { [weak self, weak task] in
                guard let self, let task else { return }
                self.demoteResident(task)
            }]
        case .refused?, nil:
            return []
        }
    }
}
