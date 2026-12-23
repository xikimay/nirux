import AppKit

extension NiruxShellView {
    struct ProductPullIndex {
        var bySession: [String: [SessionPullRequests.Task]] = [:]
        var tasks: [SessionPullRequests.Task] = []
    }

    func indexPullRequests(_ register: ProductRegister, in space: String) {
        var index = ProductPullIndex()
        for item in register.items {
            let task = SessionPullRequests.Task(item)
            if !item.isClosed { index.tasks.append(task) }
            for session in task.sessions { index.bySession[session, default: []].append(task) }
        }
        productPulls[space] = index
    }

    func sessionPullRequests(in space: String) -> [String: SessionPullRequests] {
        let local = workspaces.filter { $0.profileID == space && !$0.isClosing }
        let history = productHistory(in: space)
        let live = currentPulls(in: space)
        var result: [String: SessionPullRequests] = [:]
        for workspace in local {
            let id = workspace.id
            let saved = workspace.sessionPulls.filter { $0.space == space }
            result[id] = SessionPullRequests(session: id, tasks: productPulls[space]?.bySession[id] ?? [], history: history,
                                             saved: saved, live: live)
        }
        return result
    }

    private func currentPulls(in space: String) -> [String: SessionPullRequests.Reading] {
        var live: [String: SessionPullRequests.Reading] = [:]
        for workspace in workspaces where workspace.profileID == space && !workspace.isClosing && !workspace.isInactive {
            live[workspace.id] = workspace.currentPull
        }
        return live
    }

    func showProductPullRequests(_ reference: String) {
        let space = activeProfileID
        guard let window, let task = productPulls[space]?.tasks.first(where: { $0.reference == reference }) else { return }
        let pulls = SessionPullRequests(session: nil, tasks: [task], history: productHistory(in: space), saved: [], live: currentPulls(in: space))
        let panel = SessionPullRequestsPanel(title: task.title, branch: "Product · " + reference, pulls: pulls, at: Date(), taskOnly: true)
        panel.present(over: window)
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
        panel.present(over: window)
    }
}
