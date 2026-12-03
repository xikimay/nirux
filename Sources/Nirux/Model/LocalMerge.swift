import Foundation

/// "Keep" and "Discard" for a task without GitHub, where no pull request
/// can bring its work in. Keep brings the task's branch, with a merge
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

    /// Merges `branch` into `into`, the branches the user confirmed, only
    /// while the task is still on it and the project still has `into`
    /// checked out, clean, with no merge or rebase going on, and git finds
    /// neither a conflict nor a file on disk where the merge adds one (git
    /// overwrites an ignored file, keeping no copy). The merge commit is
    /// made from the tree checked, then the project fast-forwards to it: a
    /// project that moved meanwhile refuses, and no merge is left to abort.
    static func keep(worktree path: String, branch expectedBranch: String, into expected: String, tools: WorktreeCleanup.Tools) -> Outcome {
        let worktree: WorktreeCleanup.Worktree
        switch read(path, tools: tools) {
        case .success(let read): worktree = read
        case .failure(let refusal): return .refused(refusal.reason)
        }
        guard let branch = worktree.branch, let tip = worktree.tip else {
            return .refused("The task has no branch with commits to keep.")
        }
        guard branch == expectedBranch else { return .refused("The task is on \(branch) now, not \(expectedBranch). Nothing was merged.") }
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
        let headRead = git(["rev-parse", "--verify", "HEAD"])
        let head = headRead.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard headRead.status == 0, !head.isEmpty else { return .refused("git couldn’t read the project’s \(into): \(WorktreeCleanup.output(of: headRead))") }
        if git(["merge-base", "--is-ancestor", tip, head]).status == 0 { return .alreadyIn(branch: branch, into: into) }
        let trial = git(["merge-tree", "--write-tree", "--name-only", "--no-messages", head, tip])
        let lines = trial.stdout.split(separator: "\n").map(String.init)
        switch trial.status {
        case 0 where lines.count == 1: break
        case 1:
            return .refused("Merging \(branch) into \(into) would conflict in \(WorktreeCleanup.summarized(Array(lines.dropFirst()))). Nothing was changed.")
        default:
            return .refused("git couldn’t try the merge: \(WorktreeCleanup.output(of: trial))")
        }
        let tree = lines[0]
        let added = git(["diff", "--name-only", "-z", "--no-renames", "--diff-filter=A", head, tree])
        guard added.status == 0 else { return .refused("git couldn’t list what the merge adds: \(WorktreeCleanup.output(of: added))") }
        let inTheWay = added.stdout.split(separator: "\0").map(String.init).filter { isOccupied($0, in: project) }
        guard inTheWay.isEmpty else {
            return .refused("Merging \(branch) would replace files of the project that git doesn’t track: "
                + "\(WorktreeCleanup.summarized(inTheWay)). Move them away, then keep the task again. Nothing was changed.")
        }
        let commit = git(["commit-tree", tree, "-p", head, "-p", tip, "-m", "Merge branch '\(branch)' into \(into)"])
        let merged = commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard commit.status == 0, !merged.isEmpty else { return .refused("git couldn’t make the merge commit: \(WorktreeCleanup.output(of: commit))") }
        let update = WorktreeCleanup.git(
            ["merge", "--ff-only", "--no-overwrite-ignore", merged], in: project, tools: tools, timeout: tools.writeTimeout
        )
        guard update.status == 0 else { return .refused("git didn’t merge \(branch): \(WorktreeCleanup.output(of: update))") }
        return .kept(branch: branch, into: into)
    }

    /// Whether something stands at `path` below `project`, or where one of
    /// its folders goes. Symbolic links aren't followed.
    private static func isOccupied(_ path: String, in project: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        var current = project
        for (index, component) in components.enumerated() {
            current += "/" + component
            var info = stat()
            guard lstat(current, &info) == 0 else { return false }
            if index == components.count - 1 || info.st_mode & S_IFMT != S_IFDIR { return true }
        }
        return false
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
        /// Nothing moved, for this reason.
        case refused(String)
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

    /// Reads the task again first: its agent, running while the question
    /// was up, may have committed, detached HEAD, started a rebase or a
    /// worktree. Any change, and nothing moves. The folder to the Trash
    /// next: when it can't go, nothing else happens. Then git forgets this worktree alone (`worktree prune`
    /// would forget every one whose folder is missing, on a drive not
    /// mounted, say), and deletes the branch only if the project's branch
    /// still holds it.
    static func discard(_ plan: DiscardPlan, tools: WorktreeCleanup.Tools) -> DiscardOutcome {
        switch discardPlan(worktree: plan.worktree.path, tools: tools) {
        case .failure(let refusal): return .refused(refusal.reason)
        case .success(let now) where now != plan:
            return .refused("The task changed after the question. Discard it again to see what goes.")
        case .success: break
        }
        let trashed: URL
        do {
            trashed = try tools.trash(URL(fileURLWithPath: plan.worktree.path))
        } catch {
            return .refused("Its folder couldn’t go to the Trash: \(error.localizedDescription)")
        }
        let project = plan.worktree.mainCheckout
        // Only once the folder is gone: git deletes one still there.
        if !FileManager.default.fileExists(atPath: plan.worktree.path) {
            _ = WorktreeCleanup.git(["worktree", "remove", "--", plan.worktree.path], in: project, tools: tools, timeout: tools.writeTimeout)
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

    /// Not `--short`: with a tag of the same name, it gives "heads/main".
    private static func checkedOutBranch(_ project: String, tools: WorktreeCleanup.Tools) -> String? {
        let head = WorktreeCleanup.git(["symbolic-ref", "-q", "HEAD"], in: project, tools: tools)
        let ref = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard head.status == 0, ref.hasPrefix("refs/heads/"), ref.count > "refs/heads/".count else { return nil }
        return String(ref.dropFirst("refs/heads/".count))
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
