import AppKit

// MARK: - Space management (see ProjectStore)

extension NiruxShellView {
    func recolorSpace(profileID: String, colorHex: String) {
        guard workspaceStore.setProfileColor(id: profileID, colorHex: colorHex) else { return }
        updateSidebar()
        saveState()
        spaceSettingsSpacesChanged()
    }

    /// Asks, then deletes a space: its workspaces move to the default space.
    /// Its brief stays on disk.
    func confirmDeleteSpace(profileID: String) {
        guard profileID != WorkspaceProfile.defaultID,
              let space = profiles.first(where: { $0.id == profileID })
        else { return }
        guard !refuseToDeleteSpaceWithRunningQueue(profileID: profileID) else { return }
        guard projectStore.availability == .writable else {
            // Deleting needs projects.json: the mirror alone can't record it,
            // so the space would come back at the next launch.
            let alert = NSAlert()
            alert.messageText = "Spaces can't be deleted right now"
            alert.informativeText = "They were saved by a newer version of Nirux, or projects.json can't be read."
            runModal(alert)
            return
        }
        let count = workspaces.filter { $0.profileID == profileID && !$0.isClosing }.count
        let target = profiles.first { $0.id == WorkspaceProfile.defaultID }?.name
            ?? WorkspaceProfile.defaultProfile.name
        guard confirmSpaceDeletion(space, movingTo: target, count: count) else { return }
        deleteSpace(profileID: profileID)
    }

    /// The question before a space goes, asked by the user, or by an agent
    /// (`askedBy`: "The Lead").
    func confirmSpaceDeletion(_ space: WorkspaceProfile, movingTo destination: String, count: Int, askedBy: String? = nil) -> Bool {
        let moved = count == 0
            ? "It has no workspaces."
            : "Its \(count == 1 ? "workspace moves" : "\(count) workspaces move") to \"\(destination)\"."
        return confirmDestructiveClose(
            message: askedBy.map { "\($0) asks to delete the space \"\(space.name)\"" } ?? "Delete the space \"\(space.name)\"?",
            details: [
                moved,
                "Its defaults and setup scripts are deleted; its brief stays on disk. Folders and repositories aren't touched."
            ],
            confirmTitle: "Delete Space"
        )
    }

    /// Its shells keep the old NIRUX_PROFILE_ID until they restart.
    func moveWorkspaceToSpace(workspaceID: String, profileID: String, refocusing: Bool = true) {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
        if let refusal = moveRefusal(workspaceID: workspaceID, profileID: profileID) { return showToast(refusal) }
        // Its Board follows (`boardsFollowTheirWorkspaces`, from the store).
        guard workspaceStore.moveWorkspace(at: index, toProfile: profileID, byLead: !refocusing) else { return }
        refreshAfterWorkspaceMutation(refocusing: refocusing)
    }

    /// Why the workspace can't move there now, for a toast: its Board would
    /// follow it and leave its space's running queue to the status bar
    /// alone, so it stays, as the space isn't deleted then. Nil when it can,
    /// and for a move the store wouldn't make (nothing to say).
    func moveRefusal(workspaceID: String, profileID: String) -> String? {
        guard let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              workspaceStore.canMoveWorkspace(at: index, toProfile: profileID)
        else { return nil }
        let space = workspaces[index].profileID
        guard workspaces[index].openColumns.contains(where: \.isProjectBoard), mergeQueues(of: space).contains(where: \.isRunning)
        else { return nil }
        let name = profiles.first { $0.id == space }?.name ?? "This space"
        return "The merge queue of \(name) is running: stop it before moving the workspace of its Board"
    }

    @discardableResult
    func deleteSpace(profileID: String, refocusing: Bool = true) -> Bool {
        // Asked while the confirmation was up: a queue started meanwhile.
        guard !mergeQueues(of: profileID).contains(where: \.isRunning) else {
            if refocusing { showToast("A merge queue started in this space: stop it before deleting the space") }
            return false
        }
        guard workspaceStore.deleteProfile(id: profileID) else { return false }
        productSelections.removeValue(forKey: profileID)
        knowledgeSelections.removeValue(forKey: profileID)
        // Its workspaces go to General, and so do the texts of its ⌘N sheet.
        if let texts = newTaskDrafts.removeValue(forKey: profileID) { newTaskDrafts[WorkspaceProfile.defaultID, default: []] += texts }
        projectStore.markDeleted(profileID)
        AgreementLog.shared.forget(spaceID: profileID, heir: WorkspaceProfile.defaultID)
        catchUpState.merged[profileID] = nil
        dropAsks(ofSpace: profileID)
        mergeAsks.yeses.forget(spaceID: profileID)
        SpaceDefaultsStore.removeFiles(ofSpace: profileID)
        forgetRights(ofSpace: profileID)
        refreshAfterWorkspaceMutation(refocusing: refocusing)
        // Opened while the confirmation was up: its space is gone.
        spaceSettingsSpacesChanged()
        return true
    }
}
