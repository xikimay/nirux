import Foundation

/// "Keep" and "Discard" for a task without GitHub, where no pull request
/// can bring its work in. Keep merges the task's branch, with a merge
/// commit, into the branch checked out in the repository's main checkout
/// (the project); Discard moves the task's folder to the Trash. Neither
/// forces anything nor pushes. Runs git: call it off the main thread.
enum LocalMerge {
    enum Outcome: Equatable, Sendable {
        case kept(branch: String, into: String)
        /// The project's branch already holds the task's last commit.
        case alreadyIn(branch: String, into: String)
        /// Nothing changed, for this reason.
        case refused(String)
    }

    /// Merges into `into`, the branch the user was shown, only while the
    /// project still has it checked out, clean, with no merge or rebase
    /// going on, and git finds no conflict beforehand. A merge git stops
    /// anyway (the project moved meanwhile) is aborted.
    static func keep(worktree path: String, into expected: String, tools: WorktreeCleanup.Tools) -> Outcome {
        let worktree: WorktreeCleanup.Worktree
        switch read(path, tools: tools) {
        case .success(let read): worktree = read
        case .failure(let refusal): return .refused(refusal.reason)
        }
        guard let branch = worktree.branch, let tip = worktree.tip else {
            return .refused("The task has no branch with commits to keep.")
        }
        guard worktree.changes.isEmpty else {
            return .refused("The task has uncommitted changes: \(WorktreeCleanup.summarized(worktree.changes)). "
                + "Ask its agent to commit them, then keep it again.")
        }
        let project = worktree.mainCheckout
        let git = { (arguments: [String]) in WorktreeCleanup.git(arguments, in: project, tools: tools) }
        // A rebase detaches HEAD: named first.
        if let operation = operationInProgress(project, tools: tools) {
            return .refused("A \(operation) is in progress in the project. Finish or abort it, then keep the task again.")
        }
        guard let into = checkedOutBranch(project, tools: tools) else {
            return .refused("The project at \(project.abbreviatedPath()) has no branch checked out.")
        }
        guard into == expected else { return .refused("The project is on \(into) now, not \(expected). Nothing was merged.") }
        switch GitDetect.hasTrackedChanges(at: project, gitPath: tools.gitPath, timeout: tools.timeout) {
        case nil: return .refused("git couldn’t read the project’s changes at \(project.abbreviatedPath()).")
        case true?: return .refused("The project (\(into)) has uncommitted changes. Commit or stash them, then keep the task again.")
        case false?: break
        }
        if git(["merge-base", "--is-ancestor", tip, "HEAD"]).status == 0 { return .alreadyIn(branch: branch, into: into) }
        let trial = git(["merge-tree", "--write-tree", "--name-only", "--no-messages", "HEAD", tip])
        switch trial.status {
        case 0: break
        case 1:
            let files = trial.stdout.split(separator: "\n").dropFirst().map(String.init)
            return .refused("Merging \(branch) into \(into) would conflict in \(WorktreeCleanup.summarized(files)). Nothing was changed.")
        default:
            return .refused("git couldn’t try the merge: \(WorktreeCleanup.output(of: trial))")
        }
        // The commit checked, not the branch: it may have moved since.
        let merge = WorktreeCleanup.git(
            ["merge", "--no-ff", "--no-edit", "-m", "Merge branch '\(branch)' into \(into)", tip],
            in: project, tools: tools, timeout: tools.writeTimeout
        )
        guard merge.status == 0 else {
            if git(["rev-parse", "-q", "--verify", "MERGE_HEAD"]).status == 0 {
                _ = WorktreeCleanup.git(["merge", "--abort"], in: project, tools: tools, timeout: tools.writeTimeout)
            }
            return .refused("git didn’t merge \(branch): \(WorktreeCleanup.output(of: merge))")
        }
        return .kept(branch: branch, into: into)
    }

    // MARK: - Discard

    /// What Discard would do, as its confirmation says it.
    struct DiscardPlan: Equatable, Sendable {
        let worktree: WorktreeCleanup.Worktree
        /// The project's branch holds the task's branch: Discard deletes it.
        let isMerged: Bool
        let into: String?
    }

    enum DiscardOutcome: Equatable, Sendable {
        /// The folder is in the Trash, at `trashed`; the branch deleted or not.
        case discarded(trashed: String, branchDeleted: Bool)
        /// The folder didn't go to the Trash: nothing changed.
        case notTrashed(String)
    }

    static func discardPlan(worktree path: String, tools: WorktreeCleanup.Tools) -> Result<DiscardPlan, Refusal> {
        read(path, tools: tools).flatMap { worktree in
            // The Trash would take them along, or git would keep it.
            if !worktree.nestedWorktrees.isEmpty {
                return .failure(Refusal(reason: "Other worktrees are inside it: \(WorktreeCleanup.summarized(worktree.nestedWorktrees))."))
            }
            if worktree.isLocked { return .failure(Refusal(reason: "The worktree is locked (git worktree unlock).")) }
            // Pruning the worktree drops the only name of its commits.
            guard worktree.branch != nil else {
                return .failure(Refusal(reason: "The task has no branch checked out: its commits would be lost. Check out a branch in it first."))
            }
            let into = checkedOutBranch(worktree.mainCheckout, tools: tools)
            let isMerged = into != nil && worktree.branch != nil && worktree.tip.map { tip in
                WorktreeCleanup.git(["merge-base", "--is-ancestor", tip, "HEAD"], in: worktree.mainCheckout, tools: tools).status == 0
            } == true
            return .success(DiscardPlan(worktree: worktree, isMerged: isMerged, into: into))
        }
    }

    /// The folder to the Trash first: when it can't go, nothing else
    /// happens. Then git forgets this worktree alone (`worktree prune`
    /// would forget every one whose folder is missing, on a drive not
    /// mounted, say), and deletes the branch only if the project's branch
    /// still holds it.
    static func discard(_ plan: DiscardPlan, tools: WorktreeCleanup.Tools) -> DiscardOutcome {
        let trashed: URL
        do {
            trashed = try tools.trash(URL(fileURLWithPath: plan.worktree.path))
        } catch {
            return .notTrashed(error.localizedDescription)
        }
        let project = plan.worktree.mainCheckout
        // Only once the folder is gone: git deletes one still there.
        if !FileManager.default.fileExists(atPath: plan.worktree.path) {
            _ = WorktreeCleanup.git(["worktree", "remove", plan.worktree.path], in: project, tools: tools, timeout: tools.writeTimeout)
        }
        var deleted = false
        if plan.isMerged, let branch = plan.worktree.branch,
           WorktreeCleanup.git(["merge-base", "--is-ancestor", "refs/heads/\(branch)", "HEAD"], in: project, tools: tools).status == 0 {
            deleted = WorktreeCleanup.git(["branch", "-d", branch], in: project, tools: tools, timeout: tools.writeTimeout).status == 0
        }
        return .discarded(trashed: trashed.path, branchDeleted: deleted)
    }

    // MARK: - Reading

    struct Refusal: Error, Equatable {
        let reason: String
    }

    private static func read(_ path: String, tools: WorktreeCleanup.Tools) -> Result<WorktreeCleanup.Worktree, Refusal> {
        switch WorktreeCleanup.readWorktree(at: path, tools: tools) {
        case .worktree(let read): return .success(read)
        case .folderMissing: return .failure(Refusal(reason: "The task’s folder is gone."))
        case .unavailable(let reason): return .failure(Refusal(reason: reason))
        }
    }

    private static func checkedOutBranch(_ project: String, tools: WorktreeCleanup.Tools) -> String? {
        let head = WorktreeCleanup.git(["symbolic-ref", "-q", "--short", "HEAD"], in: project, tools: tools)
        let branch = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.status == 0 && !branch.isEmpty ? branch : nil
    }

    /// "merge" or "rebase" while git is in the middle of one.
    private static func operationInProgress(_ project: String, tools: WorktreeCleanup.Tools) -> String? {
        if WorktreeCleanup.git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], in: project, tools: tools).status == 0 { return "merge" }
        let paths = WorktreeCleanup.git(
            ["rev-parse", "--path-format=absolute", "--git-path", "rebase-merge", "--git-path", "rebase-apply"], in: project, tools: tools
        )
        let rebasing = paths.stdout.split(separator: "\n").contains { FileManager.default.fileExists(atPath: String($0)) }
        return rebasing ? "rebase" : nil
    }
}
