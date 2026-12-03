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
    /// checked out, clean, with no merge or rebase going on, git finds no
    /// conflict, and nothing stands on disk where the merge adds a file but
    /// files it removes (git overwrites an ignored file, keeping no copy).
    /// The merge commit is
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
        let leftBranch = { () -> Outcome? in
            guard let now = checkedOutBranch(project, tools: tools) else {
                return .refused("The project at \(project.abbreviatedPath()) has no branch checked out.")
            }
            return now == expected ? nil : .refused("The project is on \(now) now, not \(expected). Nothing was merged.")
        }
        // A rebase detaches HEAD: named first.
        if let operation = operationInProgress(project, tools: tools) {
            return .refused("A \(operation) is in progress in the project. Finish or abort it, then keep the task again.")
        }
        if let refusal = leftBranch() { return refusal }
        let into = expected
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
        let changes = git(["diff", "--name-status", "-z", "--no-renames", "--diff-filter=AD", head, tree])
        guard changes.status == 0 else { return .refused("git couldn’t list what the merge adds: \(WorktreeCleanup.output(of: changes))") }
        let fields = changes.stdout.split(separator: "\0").map(String.init)
        let changed = stride(from: 0, to: fields.count - 1, by: 2).map { (status: fields[$0], path: fields[$0 + 1]) }
        // On a disk that ignores case, the README.md it adds is the Readme.md it removes.
        let removed = Set(changed.filter { $0.status == "D" }.compactMap { entry(at: project + "/" + $0.path).map(FileID.init) })
        let inTheWay = changed.filter { $0.status == "A" }.map(\.path).filter { path in
            occupant(of: path, in: project).map { !holdsOnly(removed, at: $0) } ?? false
        }
        guard inTheWay.isEmpty else {
            return .refused("Merging \(branch) would replace files of the project that git doesn’t track: "
                + "\(WorktreeCleanup.summarized(inTheWay)). Move them away, then keep the task again. Nothing was changed.")
        }
        let commit = git(["commit-tree", tree, "-p", head, "-p", tip, "-m", "Merge branch '\(branch)' into \(into)"])
        let merged = commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard commit.status == 0, !merged.isEmpty else { return .refused("git couldn’t make the merge commit: \(WorktreeCleanup.output(of: commit))") }
        // git fast-forwards whatever branch is checked out by now.
        if let refusal = leftBranch() { return refusal }
        let update = WorktreeCleanup.git(
            ["merge", "--ff-only", "--no-overwrite-ignore", merged], in: project, tools: tools, timeout: tools.writeTimeout
        )
        guard update.status == 0 else { return .refused("git didn’t merge \(branch): \(WorktreeCleanup.output(of: update))") }
        return .kept(branch: branch, into: into)
    }

    /// What stands on disk at `path` below `project`, or where one of its
    /// folders goes.
    private static func occupant(of path: String, in project: String) -> String? {
        let components = path.split(separator: "/")
        var current = project
        for (index, component) in components.enumerated() {
            current += "/" + component
            guard let info = entry(at: current) else { return nil }
            if index == components.count - 1 || info.st_mode & S_IFMT != S_IFDIR { return current }
        }
        return nil
    }

    /// Whether everything at `path`, folders aside, is among `files`.
    private static func holdsOnly(_ files: Set<FileID>, at path: String) -> Bool {
        guard let info = entry(at: path) else { return true }
        guard info.st_mode & S_IFMT == S_IFDIR else { return files.contains(FileID(info)) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return names.allSatisfy { holdsOnly(files, at: path + "/" + $0) }
    }

    /// A file on disk, whatever name reaches it.
    private struct FileID: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    /// A symbolic link itself, not what it points to.
    private static func entry(at path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    // MARK: - Discard

    /// What Discard would do, as its confirmation says it.
    struct DiscardPlan: Equatable, Sendable {
        let worktree: WorktreeCleanup.Worktree
        /// The project's branch holds the task's branch: Discard deletes it.
        let isMerged: Bool
        let into: String?

        /// Whether Discard would do the same beyond the folder, which goes
        /// to the Trash whatever was written in it since.
        func treatsBranchAlike(_ other: DiscardPlan) -> Bool {
            (worktree.branch, worktree.tip, into, isMerged) == (other.worktree.branch, other.worktree.tip, other.into, other.isMerged)
        }
    }

    enum DiscardOutcome: Equatable, Sendable {
        /// The folder is in the Trash, at `trashed`; `problem` says what git
        /// didn't do as the question said.
        case discarded(trashed: String, branchDeleted: Bool, problem: String?)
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
    /// worktree. Any of these, and nothing moves. The folder to the Trash
    /// next: when it can't go, nothing else happens. Then git forgets this
    /// worktree alone (`worktree prune` would forget every one whose folder
    /// is missing, on a drive not mounted, say), and deletes the branch only
    /// if the project's branch still holds it.
    static func discard(_ plan: DiscardPlan, tools: WorktreeCleanup.Tools) -> DiscardOutcome {
        switch discardPlan(worktree: plan.worktree.path, tools: tools) {
        case .failure(let refusal): return .refused(refusal.reason)
        case .success(let now) where !now.treatsBranchAlike(plan):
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
        let git = { (arguments: [String]) in WorktreeCleanup.git(arguments, in: project, tools: tools, timeout: tools.writeTimeout) }
        let kept = { (problem: String?) in DiscardOutcome.discarded(trashed: trashed.path, branchDeleted: false, problem: problem) }
        // Only once the folder is gone: git deletes one still there.
        let removal = FileManager.default.fileExists(atPath: plan.worktree.path) ? nil : git(["worktree", "remove", "--", plan.worktree.path])
        guard let removal, removal.status == 0 else {
            return kept("git still lists its worktree: \(removal.map { WorktreeCleanup.output(of: $0) } ?? "its folder is back")")
        }
        guard plan.isMerged, let branch = plan.worktree.branch else { return kept(nil) }
        guard git(["merge-base", "--is-ancestor", "refs/heads/\(branch)", "HEAD"]).status == 0 else {
            return kept("The project’s branch no longer holds all of \(branch).")
        }
        let deletion = git(["branch", "-d", branch])
        guard deletion.status == 0 else { return kept("git didn’t delete \(branch): \(WorktreeCleanup.output(of: deletion))") }
        if let stateDirectory = tools.reviewStateDirectory {
            BranchReview.Store(repository: plan.worktree.commonDirectory, branch: branch, stateDirectory: stateDirectory)?.delete()
        }
        return .discarded(trashed: trashed.path, branchDeleted: true, problem: nil)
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
