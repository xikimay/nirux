import AppKit

// MARK: - Keep or discard a task without GitHub

/// "Keep in Project…" and "Discard Task…" in a task's ⋯ menu, where no pull
/// request can do the job: the repository has no github.com remote, or gh
/// is missing or signed out. `LocalMerge` runs git.
extension NiruxShellView {
    static let keepTitle = "Keep in Project…"
    static let discardTitle = "Discard Task…"

    /// The git folder of a task in a linked worktree of a repository
    /// without GitHub, nil elsewhere. Reads a few small files, so the
    /// sidebar can ask while building its menu.
    func localMergeGitDirectory(workspaceIndex: Int) -> String? {
        guard let path = worktreePath(workspaceIndex: workspaceIndex),
              FileManager.default.fileExists(atPath: path),
              let gitDir = Self.linkedWorktree(holding: path)?.gitDir
        else { return nil }
        let reachable = GitHub.CLI.installedPath() != nil
            && Self.gitHubCLISignedIn(environment: ProcessInfo.processInfo.environment, home: NSHomeDirectory())
        return Self.offersLocalMerge(gitDir: gitDir, gitHubReachable: reachable) ? gitDir : nil
    }

    nonisolated static func offersLocalMerge(gitDir: String, gitHubReachable: Bool) -> Bool {
        !gitHubReachable || !hasGitHubRemote(config: (try? String(contentsOfFile: commonDirectory(of: gitDir) + "/config", encoding: .utf8)) ?? "")
    }

    /// A linked worktree's git folder is `<common>/worktrees/<name>`.
    nonisolated static func commonDirectory(of gitDir: String) -> String {
        ((gitDir as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
    }

    /// The branch a git dir's HEAD names; nil when detached.
    nonisolated static func headBranch(gitDir: String) -> String? {
        guard let head = try? String(contentsOfFile: gitDir + "/HEAD", encoding: .utf8), head.hasPrefix("ref: refs/heads/") else { return nil }
        let branch = head.dropFirst("ref: refs/heads/".count).trimmingCharacters(in: .whitespacesAndNewlines)
        return branch.isEmpty ? nil : branch
    }

    /// Whether a git config file gives a remote a github.com address
    /// (`url` or `pushurl` in a `[remote "…"]` section). Neither its
    /// includes nor SSH host aliases are followed: that takes ssh.
    nonisolated static func hasGitHubRemote(config: String) -> Bool {
        var inRemote = false
        for line in config.split(whereSeparator: \.isNewline) {
            let entry = line.trimmingCharacters(in: .whitespaces)
            if entry.hasPrefix("[") {
                inRemote = entry.lowercased().hasPrefix("[remote ")
                continue
            }
            guard inRemote, let equals = entry.firstIndex(of: "=") else { continue }
            let key = entry[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = entry[entry.index(after: equals)...].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: ["\""])
            if ["url", "pushurl"].contains(key), let repository = GitHubRepository(remoteURL: value), GitHub.isGitHubHost(repository.host) {
                return true
            }
        }
        return false
    }

    /// Whether gh has a github.com account, from a token variable or its
    /// hosts file, without running gh: `gh auth logout` removes the host.
    nonisolated static func gitHubCLISignedIn(environment: [String: String], home: String) -> Bool {
        if ["GH_TOKEN", "GITHUB_TOKEN"].contains(where: { environment[$0]?.isEmpty == false }) { return true }
        let folder = environment["GH_CONFIG_DIR"] ?? environment["XDG_CONFIG_HOME"].map { $0 + "/gh" } ?? home + "/.config/gh"
        let hosts = (try? String(contentsOfFile: folder + "/hosts.yml", encoding: .utf8)) ?? ""
        return hosts.split(whereSeparator: \.isNewline).contains { $0 == "github.com:" }
    }

    // MARK: Keep

    /// Names where it lands before merging.
    func keepInProject(_ workspace: WorkspaceState) {
        guard let index = workspaces.firstIndex(where: { $0 === workspace }), let gitDir = localMergeGitDirectory(workspaceIndex: index),
              let path = Self.worktreeCleanupPath(forCwd: workspace.cwd)
        else { return }
        let title = workspace.title
        guard let branch = Self.headBranch(gitDir: gitDir) else {
            return showWorktreeCleanupNotice(message: "Can’t keep “\(title)”", lines: ["The task has no branch checked out."])
        }
        guard let into = Self.headBranch(gitDir: Self.commonDirectory(of: gitDir)) else {
            return showWorktreeCleanupNotice(message: "Can’t keep “\(title)”", lines: ["The project has no branch checked out."])
        }
        let alert = NSAlert()
        alert.messageText = "Merge \(branch) into \(into)?"
        alert.informativeText = "“\(title)” comes into the project’s \(into) with a merge commit. Nothing is pushed."
        alert.addButton(withTitle: "Merge")
        alert.addButton(withTitle: "Cancel")
        guard runModal(alert) == .alertFirstButtonReturn else { return }
        // The project too: two Keeps there would race.
        let keys: Set = [path.comparablePath, Self.commonDirectory(of: gitDir).comparablePath]
        guard worktreeCleanupsInFlight.isDisjoint(with: keys) else { return showToast(Self.localMergeBusyText) }
        worktreeCleanupsInFlight.formUnion(keys)
        let tools = worktreeCleanupTools()
        Self.offMain({ LocalMerge.keep(worktree: path, branch: branch, into: into, tools: tools) }) { [weak self] outcome in
            guard let self else { return }
            worktreeCleanupsInFlight.subtract(keys)
            switch outcome {
            case .kept(let branch, let into): showToast("Kept “\(title)”: \(branch) is merged into \(into)")
            case .alreadyIn(let branch, let into): showToast("\(into) already holds \(branch)")
            case .refused(let reason): showWorktreeCleanupNotice(message: "Can’t keep “\(title)”", lines: [reason])
            }
        }
    }

    // MARK: Discard

    /// Checks, says exactly what goes, ends the task's sessions, then moves
    /// the folder to the Trash before closing anything: a process still
    /// running there, or a folder that can't go, leaves the task open.
    func discardTask(_ workspace: WorkspaceState) {
        guard let index = workspaces.firstIndex(where: { $0 === workspace }), localMergeGitDirectory(workspaceIndex: index) != nil,
              let path = Self.worktreeCleanupPath(forCwd: workspace.cwd)
        else { return }
        let key = path.comparablePath
        guard worktreeCleanupsInFlight.insert(key).inserted else { return showToast(Self.localMergeBusyText) }
        let title = workspace.title
        let refuse = { [weak self] (lines: [String]) in
            guard let self else { return }
            worktreeCleanupsInFlight.remove(key)
            offerToCloseOnly(worktreeCleanupCandidate(path: path), message: "Can’t discard “\(title)”", lines: lines)
        }
        let inUse = worktreeCleanupCandidate(path: path).inUseProblems
        guard inUse.isEmpty else { return refuse(inUse) }
        let tools = worktreeCleanupTools()
        Self.offMain({ LocalMerge.discardPlan(worktree: path, tools: tools) }) { [weak self] planned in
            guard let self else { return }
            let plan: LocalMerge.DiscardPlan
            switch planned {
            case .failure(let refusal): return refuse([refusal.reason])
            case .success(let found): plan = found
            }
            let shown = worktreeCleanupCandidate(path: path)
            guard confirmDestructiveClose(message: "Discard “\(title)”?", details: Self.discardLines(plan, candidate: shown), confirmTitle: "Discard")
            else {
                worktreeCleanupsInFlight.remove(key)
                return
            }
            // Opened or edited while the question was up.
            let candidate = worktreeCleanupCandidate(path: path)
            guard candidate.inUseProblems.isEmpty, Set(candidate.workspaceIDs) == Set(shown.workspaceIDs) else {
                return refuse(candidate.inUseProblems.isEmpty ? ["Something opened in its folder meanwhile. Nothing was discarded."] : candidate.inUseProblems)
            }
            let act = OwnAct(
                kind: .cleanup, title: title, names: [plan.worktree.branch].compactMap { $0 }, workspaceID: workspace.id,
                spaceID: workspace.profileID, call: nil
            )
            // As Clean Up: an Explain finishing later would write the review again.
            Self.stoppingExplains(in: path) { [weak self] resumeExplains in
                guard let self else { return resumeExplains() }
                endSessions(of: candidate) { [weak self] stop in
                    guard let self else { return resumeExplains() }
                    let failed = { (lines: [String]) in
                        resumeExplains()
                        self.worktreeCleanupsInFlight.remove(key)
                        self.showWorktreeCleanupNotice(
                            message: "Couldn’t discard “\(title)”",
                            lines: lines + ["The task stays open with its sessions ended; its folder and branch are as they were."]
                        )
                    }
                    if let stop { return failed([stop]) }
                    Self.offMain({
                        act.noting({ LocalMerge.discard(plan, tools: tools) }, isDone: { if case .discarded = $0 { true } else { false } })
                    }) { [weak self] outcome in
                        guard let self else { return resumeExplains() }
                        switch outcome {
                        case .refused(let reason):
                            failed([reason])
                        case .discarded(_, let branchDeleted, let problem):
                            resumeExplains()
                            worktreeCleanupsInFlight.remove(key)
                            expireProjectBoardWorktrees()
                            let kept = closeWorkspaces(of: candidate)
                            if !kept.isEmpty { showKeptOpenNotice(kept, of: candidate) }
                            offerToCopy(from: [candidate])
                            let branch = plan.worktree.branch.map { branchDeleted ? "; branch \($0) deleted" : "; branch \($0) kept" } ?? ""
                            let message = "Discarded “\(title)”: its folder is in the Trash\(branch)"
                            if let problem { showWorktreeCleanupNotice(message: message, lines: [problem]) } else { showToast(message) }
                        }
                    }
                }
            }
        }
    }

    /// Ends the sessions of the candidate's workspaces, leaving them open,
    /// and waits for them and any process working in the folder, as Clean
    /// Up does: nothing may write there once it's in the Trash. `then`
    /// gets why Discard stops, or nil.
    private func endSessions(of candidate: WorktreeCleanupCandidate, then: @escaping @MainActor @Sendable (_ stop: String?) -> Void) {
        let snapshot = ProcessSnapshot()
        // A failed read sees no process at all.
        guard !snapshot.isEmpty else { return then("Nirux couldn't read the running processes.") }
        let terminals = worktreeWorkspaces(of: candidate, closingToo: true).flatMap(\.columns).compactMap(\.pty)
        let processes = terminals.compactMap(\.shellPID).flatMap { snapshot.tree(of: $0) }
        terminals.forEach { $0.hangUp() }
        Self.waitForExit(processes, workingIn: candidate.path.comparablePath) { stillRunning in
            then(stillRunning.isEmpty ? nil : "Still running after \(Int(Self.exitTimeout)) s: \(stillRunning.joined(separator: ", ")).")
        }
    }

    /// What Discard's question lists: the folder and what's in it, the
    /// branch, the workspaces and agents it closes.
    static func discardLines(_ plan: LocalMerge.DiscardPlan, candidate: WorktreeCleanupCandidate) -> [String] {
        let folder = plan.worktree.path.abbreviatedPath()
        let changes = plan.worktree.changes
        var lines = [changes.isEmpty
            ? "Its folder goes to the Trash: \(folder)."
            : "Its folder goes to the Trash with its uncommitted changes (\(WorktreeCleanup.summarized(changes))): \(folder)."]
        if let branch = plan.worktree.branch {
            let into = plan.into ?? "the project"
            lines.append(plan.isMerged
                ? "Branch \(branch) is deleted: \(into) holds all of it."
                : "Branch \(branch) stays: \(into) doesn’t hold all of it. Delete it yourself once you don’t need it.")
        }
        if !candidate.workspaces.isEmpty {
            let agents = candidate.agents.map { "\($0.agent.name) \($0.statusDescription)" }
            let ending = agents.isEmpty ? "" : ", ending \(agents.joined(separator: ", "))"
            lines.append("It closes \(WorktreeCleanupCandidate.quotedList(candidate.workspaces.map(\.title)))\(ending).")
            lines += WorkspaceClosePolicy.unsentDetails(candidate.agents)
        }
        return lines
    }

    private static let localMergeBusyText = "Nirux is still keeping or cleaning up a task here: try again in a moment"
}
