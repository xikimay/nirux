import AppKit

extension NiruxShellView {
    func indexPullRequests(_ register: ProductRegister, in space: String) {
        var index: [String: [SessionPullRequests.Task]] = [:]
        for item in register.items where !item.sessions.isEmpty {
            let task = SessionPullRequests.Task(item)
            for session in task.sessions { index[session, default: []].append(task) }
        }
        productPulls[space] = index
    }

    func sessionPullRequests(in space: String) -> [String: SessionPullRequests] {
        let local = workspaces.filter { $0.profileID == space && !$0.isClosing }
        let history = productHistory(in: space)
        var live: [String: SessionPullRequests.Reading] = [:]
        for workspace in local where !workspace.isInactive { live[workspace.id] = workspace.currentPull }
        var result: [String: SessionPullRequests] = [:]
        for workspace in local {
            let id = workspace.id
            let saved = workspace.sessionPulls.filter { $0.space == space }
            result[id] = SessionPullRequests(session: id, tasks: productPulls[space]?[id] ?? [], history: history,
                                             saved: saved, live: live)
        }
        return result
    }

    func showSessionPullRequests(_ workspace: WorkspaceState, read: @escaping GitHub.CLI.Runner = GitHub.CLI.installed) {
        let space = workspace.profileID
        guard let window, space == activeProfileID, let pulls = sessionPullRequests(in: space)[workspace.id] else { return }
        let repository = workspace.gitContext?.upstreamRepository?.ownerAndName
        let branch = workspace.gitBranch.map { ([repository, $0].compactMap { $0 }).joined(separator: " · ") }
        let checkout = branch.map { "Current · " + $0 } ?? "No current branch"
        let status = workspace.pullRequestReadFailed ? "GitHub read failed · " + checkout : checkout
        let panel = SessionPullRequestsPanel(title: workspace.title, branch: status, pulls: pulls, at: Date())
        let apply: @MainActor @Sendable (SessionPullRequests.Key, SessionPullRequests.Observation?) -> Void = {
            [weak self, weak workspace, weak panel] key, link in
            guard let self, let panel, panel.parent != nil, let workspace else { return }
            guard space == activeProfileID, workspace.profileID == space, !workspace.isClosing,
                  workspaces.contains(where: { $0 === workspace }) else { return panel.close() }
            let previous = workspace.sessionPulls
            if let link {
                workspace.remember(link)
            } else {
                workspace.sessionPulls.removeAll { $0.linked && $0.space == space && $0.url == key.url }
            }
            guard saveState() else {
                workspace.sessionPulls = previous
                return panel.setMessage("Couldn’t save this link. Try again.", error: true)
            }
            if let next = sessionPullRequests(in: space)[workspace.id] { panel.show(next, at: Date()) }
            scheduleMetadataRefresh()
        }
        panel.onUnlink = { apply($0, nil) }
        panel.onLink = { [weak panel] key in
            Self.offMain({ SessionPullRequests.verify(key, space: space, date: Date(), read: read) }) { [weak panel] result in
                guard let result else {
                    panel?.setMessage("GitHub couldn’t verify this pull request. Check the URL and gh access.", error: true)
                    return
                }
                apply(key, result)
            }
        }
        panel.setFrameTopLeftPoint(NSPoint(x: window.frame.midX - panel.frame.width / 2, y: window.frame.maxY - 70))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }
}
