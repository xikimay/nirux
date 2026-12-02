import AppKit

// MARK: - Lead and team (`SpaceDefaults.team`)

extension NiruxShellView {
    /// Whether the space shows its Lead, Board, merge queue, day plan and daily pass.
    func hasTeam(inSpace spaceID: String) -> Bool {
        SpaceDefaultsStore.defaults(forSpace: spaceID).hasTeam
    }

    /// Every space made from nothing comes from here: its team off, until a Lead starts in it or the user turns it on.
    @discardableResult
    func makeSpace(named name: String, colorHex: String?, anchors: [SpaceAnchor]) -> WorkspaceProfile {
        let space = workspaceStore.createProfile(named: name, colorHex: colorHex, anchors: anchors, select: false)
        changeSpaceDefaults(spaceID: space.id) { $0.team = false }
        return space
    }

    /// Space Settings › Lead, "Lead and team". Off waits for a running merge queue to be stopped, and closes the Lead
    /// first, asking as its own switch does: a close the user cancels keeps the team.
    func setTeam(_ on: Bool, spaceID: String) {
        if !on, mergeQueues(of: spaceID).contains(where: \.isRunning) {
            showToast("The space’s merge queue is running: stop it on the Board first.")
            return refreshSpaceSettingsLead()
        }
        guard !on, leadWorkspace(inSpace: spaceID) != nil else { return saveTeam(on, spaceID: spaceID) }
        stopLead(spaceID: spaceID) { [weak self] in self?.saveTeam(false, spaceID: spaceID) }
    }

    /// Off, the space's Board closes too.
    private func saveTeam(_ on: Bool, spaceID: String) {
        changeSpaceDefaults(spaceID: spaceID) { $0.team = on }
        if !hasTeam(inSpace: spaceID), let board = projectBoardLocation(projectID: spaceID) {
            closeBoard(board)
            relayout(animated: false)
            saveState()
        }
        refreshSpaceSettingsLead()
        updateSidebar()
    }
}
