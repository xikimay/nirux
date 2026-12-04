import AppKit

// MARK: - Lead and team (`SpaceDefaults.team`)

extension NiruxShellView {
    /// Whether the space shows its Lead, Board, merge queue, day plan and daily pass.
    func hasTeam(inSpace spaceID: String) -> Bool {
        SpaceDefaultsStore.defaults(forSpace: spaceID).hasTeam
    }

    func noBoardWithoutTeam(spaceID: String) -> String {
        "\(profiles.first { $0.id == spaceID }?.name ?? "This space") has no Board: its Lead and team are off"
    }

    /// Space Settings › Lead, "Lead and team". Off is refused while one of the space's merge queues runs, and
    /// closes the Lead first, asking as its own switch does: a close the user cancels keeps the team.
    func setTeam(_ on: Bool, spaceID: String) {
        if !on, keepsTeamForItsQueue(spaceID: spaceID) { return }
        guard !on, leadWorkspace(inSpace: spaceID) != nil else { return saveTeam(on, spaceID: spaceID) }
        stopLead(spaceID: spaceID) { [weak self] in self?.saveTeam(false, spaceID: spaceID) }
    }

    /// Off, the space's Board closes too, and its queues' notices go for good: on again, it shows no old stop as new.
    /// The Lead may have started a queue while its close was asked.
    private func saveTeam(_ on: Bool, spaceID: String) {
        if !on, keepsTeamForItsQueue(spaceID: spaceID) { return }
        changeSpaceDefaults(spaceID: spaceID) { $0.team = on ? nil : false }
        if !hasTeam(inSpace: spaceID) {
            dismissedMergeQueueNotices.formUnion(mergeQueues(of: spaceID).map(\.key))
            if let board = projectBoardLocation(projectID: spaceID) {
                closeBoard(board)
                relayout(animated: false)
                saveState()
            }
        }
        refreshSpaceSettingsLead()
        updateSidebar()
        updateMergeQueueStatusBar()
    }

    private func keepsTeamForItsQueue(spaceID: String) -> Bool {
        guard mergeQueues(of: spaceID).contains(where: \.isRunning) else { return false }
        showToast("The space’s merge queue is running: stop it on the Board first.")
        refreshSpaceSettingsLead()
        return true
    }
}
