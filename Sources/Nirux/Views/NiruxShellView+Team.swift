import AppKit

// MARK: - Lead and team (`SpaceDefaults.team`)

extension NiruxShellView {
    /// Whether the space shows its Lead, Board, merge queue, day plan and daily pass.
    func hasTeam(inSpace spaceID: String) -> Bool {
        SpaceDefaultsStore.defaults(forSpace: spaceID).hasTeam
    }

    /// Every new space comes from here: its team off, until a Lead starts in it or the user turns it on.
    @discardableResult
    func makeSpace(named name: String, colorHex: String?, anchors: [SpaceAnchor]) -> WorkspaceProfile {
        let space = workspaceStore.createProfile(named: name, colorHex: colorHex, anchors: anchors, select: false)
        changeSpaceDefaults(spaceID: space.id) { $0.team = false }
        return space
    }

    /// Space Settings › Lead, "Lead and team". Off closes the Lead first, asking as its own switch does: while it
    /// stays, so does the team.
    func setTeam(_ on: Bool, spaceID: String) {
        if !on, leadWorkspace(inSpace: spaceID) != nil {
            stopLead(spaceID: spaceID)
            guard leadWorkspace(inSpace: spaceID) == nil else { return refreshSpaceSettingsLead() }
        }
        changeSpaceDefaults(spaceID: spaceID) { $0.team = on }
        refreshSpaceSettingsLead()
        updateSidebar()
    }
}
