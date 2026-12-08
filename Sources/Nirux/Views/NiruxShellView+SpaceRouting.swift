import AppKit

// MARK: - Routing new workspaces (docs/design/spaces.md, "Routing")

struct ConfirmedCodexLaunch: Equatable, Sendable {
    let spaceID: String
    let spaceName: String
    let mode: CodexLaunchMode
}

extension NiruxShellView {
    func codexLaunchForConfirmation(in spaceID: String) -> ConfirmedCodexLaunch {
        ConfirmedCodexLaunch(spaceID: spaceID, spaceName: profiles.first { $0.id == spaceID }?.name ?? spaceID,
                             mode: Self.codexLaunchMode(inSpace: spaceID))
    }

    /// A worktree may already exist in another space, or routing may have changed while the sheet was open.
    func withConfirmedCodexLaunch(
        _ confirmed: ConfirmedCodexLaunch?, required: Bool, in spaceID: String, folder: String,
        ifDeclined: @escaping @MainActor () -> Void = {}, open: @escaping @MainActor (CodexLaunchMode?) -> Void
    ) {
        guard required else { return open(nil) }
        if let confirmed, confirmed.spaceID == spaceID { return open(confirmed.mode) }
        let destination = codexLaunchForConfirmation(in: spaceID)
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.confirmCodexLaunch(destination, in: folder),
                      self.profiles.contains(where: { $0.id == spaceID }) else { return ifDeclined() }
                open(destination.mode)
            }
        }
    }

    func confirmCodexLaunch(_ destination: ConfirmedCodexLaunch, in folder: String) -> Bool {
        confirmDestructiveClose(
            message: "Start Codex in \(NiruxURLRequest.displaySafe(destination.spaceName))?",
            details: [NiruxURLRequest.displaySafe(folder), destination.mode.displayName], confirmTitle: "Start Codex"
        )
    }

    /// Where a plain new workspace of a space opens: its default anchor's
    /// folder (a repository's main checkout), else the first of its other
    /// anchors' folders still there (the default one moved), else the home
    /// folder. Also the home folder for a space that doesn't exist. A stat
    /// on the main thread, so a terminal never starts in a folder that is
    /// gone: an anchor on a network volume that went away waits for it.
    func defaultFolder(forSpace spaceID: String) -> String {
        defaultFolderAnchor(forSpace: spaceID)?.folder ?? sideEffects.homeDirectory()
    }

    /// The anchor whose folder `defaultFolder(forSpace:)` opens in, or nil
    /// for the home folder.
    func defaultFolderAnchor(forSpace spaceID: String) -> SpaceAnchor? {
        let anchors = profiles.first { $0.id == spaceID }?.anchors ?? []
        return ([anchors.defaultAnchor].compactMap { $0 } + anchors).first { anchor in
            anchor.folder.map(NiruxURLRequest.directoryExists) == true
        }
    }

    /// A space has a repository or folder: only then is git asked where a
    /// new workspace's folder belongs.
    var routesByAnchor: Bool {
        profiles.contains { $0.anchors.contains(where: \.isKnown) }
    }

    /// Decides the space of a workspace about to open on `folder`, then
    /// calls `open` with it. Git names the folder's repository off the main
    /// thread, and only once a space has an anchor: until then `open` runs
    /// at once. The parent's space is read when deciding, so a parent moved
    /// meanwhile counts where it is now.
    func routeWorkspace(
        folder: String,
        parentWorkspaceID: String? = nil,
        startedFromSpaceID: String?,
        open: @escaping @MainActor @Sendable (SpaceRouting.Decision) -> Void
    ) {
        guard routesByAnchor else {
            return open(decideSpace(identity: nil, parentWorkspaceID: parentWorkspaceID, startedFromSpaceID: startedFromSpaceID))
        }
        Self.identifyOffMain(folder, timeout: sideEffects.routingTimeout) { [weak self] identity in
            guard let self else { return }
            open(self.decideSpace(identity: identity, parentWorkspaceID: parentWorkspaceID, startedFromSpaceID: startedFromSpaceID))
        }
    }

    func decideSpace(identity: FolderIdentity?, parentWorkspaceID: String?, startedFromSpaceID: String?) -> SpaceRouting.Decision {
        let parentSpaceID = parentWorkspaceID.flatMap { id in
            workspaces.first { $0.id == id && !$0.isClosing }?.profileID
        }
        return SpaceRouting.route(
            identity: identity, parentSpaceID: parentSpaceID, startedFromSpaceID: startedFromSpaceID,
            spaces: workspaceStore.profiles
        )
    }

    /// A workspace the user opened from a space on an existing folder (Open
    /// Worktree, the board, a worktree made in the panel): it goes where
    /// its folder belongs, else to its parent's space, else to that space.
    func openRoutedWorkspace(
        title: String,
        cwd: String,
        agent: CodingAgent? = nil,
        parentWorkspaceID: String? = nil,
        startedFromSpaceID: String?,
        worktreeBranch: String? = nil
    ) {
        routeWorkspace(folder: cwd, parentWorkspaceID: parentWorkspaceID, startedFromSpaceID: startedFromSpaceID) { [weak self] decision in
            self?.addWorkspace(title: title, cwd: cwd, agent: agent, profileID: decision.spaceID, worktreeBranch: worktreeBranch)
            self?.saveState()
        }
    }

    /// The setup script of the anchor that routed a new worktree, if it has
    /// one (see SpaceSetupScript).
    func setupScript(for decision: SpaceRouting.Decision) -> URL? {
        guard decision.reason == .anchor, let anchor = decision.anchor else { return nil }
        return SpaceSetupScript.scriptToRun(spaceID: decision.spaceID, anchor: anchor)
    }

    /// `nirux://new-workspace`. From a Nirux terminal, `requestedSpaceID`
    /// is the space its shell started in; a request from outside, or one
    /// the user confirmed, names none and goes where its folder belongs,
    /// else to the default space, with the banner that says so.
    func openRequestedWorkspace(
        title: String?, cwd: String?, agent: CodingAgent?, requestedSpaceID: String?, startedOutsideNirux: Bool = false,
        confirmedCodexLaunch: ConfirmedCodexLaunch? = nil
    ) {
        let folder = cwd ?? defaultFolder(forSpace: requestedSpaceID ?? WorkspaceProfile.defaultID)
        routeWorkspace(folder: folder, startedFromSpaceID: requestedSpaceID) { [weak self] decision in
            guard let self else { return }
            let workspaceID = UUID().uuidString
            // From a Nirux terminal: an agent asked for it.
            self.withConfirmedCodexLaunch(confirmedCodexLaunch, required: startedOutsideNirux && agent == .codex,
                                          in: decision.spaceID, folder: folder) { mode in
                self.addWorkspace(
                    title: title, cwd: folder, agent: agent, profileID: decision.spaceID, workspaceID: workspaceID,
                    startedOutsideNirux: startedOutsideNirux, codexMode: mode, startedByAgent: !startedOutsideNirux
                )
                self.saveState()
                if decision.reason == .general { self.presentSpaceArrival(workspaceID: workspaceID) }
            }
        }
    }

    /// Off the main thread through a nonisolated function, so the closure
    /// can't inherit this view's main-actor isolation (see NewTask).
    nonisolated static func identifyOffMain(
        _ folder: String,
        timeout: TimeInterval = FolderIdentity.routingTimeout,
        completion: @escaping @MainActor @Sendable (FolderIdentity?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let identity = FolderIdentity.identify(folder, timeout: timeout)
            DispatchQueue.main.async { @MainActor in
                completion(identity)
            }
        }
    }

    // MARK: - The banner

    /// Says a workspace opened in the default space because no space claims
    /// its folder (docs/design/spaces.md, "Routing", rule 4), with "Move to…"
    /// and "Anchor to…".
    func presentSpaceArrival(workspaceID: String) {
        // The user didn't cause it: an Undo they may still want keeps its place.
        guard !showsUndo else { arrivalAfterUndo = workspaceID; return }
        // Shown after an Undo, it may have moved to a space since.
        guard let workspace = workspaces.first(where: { $0.id == workspaceID && $0.profileID == WorkspaceProfile.defaultID }) else { return }
        let general = profiles.first { $0.id == WorkspaceProfile.defaultID }?.name ?? WorkspaceProfile.defaultProfile.name
        let move = ActionBanner.Action(title: Self.moveToSpaceTitle) { [weak self] in
            ActionBanner.pop(self?.spaceArrivalMoveMenu(workspaceID: workspaceID), under: $0)
        }
        let anchor = ActionBanner.Action(title: Self.anchorToSpaceTitle) { [weak self] in
            ActionBanner.pop(self?.spaceArrivalAnchorMenu(workspaceID: workspaceID), under: $0)
        }
        presentBanner(
            "“\(NiruxURLRequest.displaySafe(workspace.title, limit: 60))” opened in \(general): no space has its folder.",
            actions: (profiles.count > 1 ? [move] : []) + [anchor]
        )
    }

    static let moveToSpaceTitle = "Move to…"
    static let anchorToSpaceTitle = "Anchor to…"

    /// The spaces the workspace can move to.
    func spaceArrivalMoveMenu(workspaceID: String) -> NSMenu? {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID && !$0.isClosing }) else { return nil }
        let targets = profiles.filter { $0.id != workspace.profileID }
        guard !targets.isEmpty else { return nil }
        let menu = NSMenu()
        for space in targets {
            menu.addClosureItem(title: space.name) { [weak self] in
                self?.dismissBanner()
                self?.moveWorkspaceToSpace(workspaceID: workspaceID, profileID: space.id)
            }
        }
        return menu
    }

    /// The spaces its folder's repository (or the folder) can be anchored
    /// to, then "New Space…".
    func spaceArrivalAnchorMenu(workspaceID: String) -> NSMenu? {
        guard workspaces.contains(where: { $0.id == workspaceID && !$0.isClosing }) else { return nil }
        let menu = NSMenu()
        for space in profiles where space.id != WorkspaceProfile.defaultID {
            menu.addClosureItem(title: space.name) { [weak self] in
                self?.dismissBanner()
                self?.anchorWorkspaceFolder(workspaceID: workspaceID, toSpace: space.id)
            }
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addClosureItem(title: "New Space…") { [weak self] in
            self?.dismissBanner()
            self?.showNewSpacePanel(suggestingFolderOf: workspaceID)
        }
        return menu
    }
}
