import Foundation
import os

struct GitResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

// MARK: - Git Worktree Operations

enum GitWorktree {
    static func siblingPath(for branch: String, mainCheckout: String) -> String {
        let main = URL(fileURLWithPath: mainCheckout)
        let suffix = branch.replacingOccurrences(of: "/", with: "-")
        return main.deletingLastPathComponent().appendingPathComponent(main.lastPathComponent + "." + suffix).path
    }

    private static let creationLocks = OSAllocatedUnfairLock(initialState: [String: NSLock]())
    /// The wait behind another creation's checkout and hook: shorter than
    /// `start_task`'s (`LeadTools.workTimeout`), so the Lead hears why.
    static let creationPatience: TimeInterval = 240
    static let creationUnderWay = "Another worktree is still being created in this repository. Try again once it opens."

    /// Held while a worktree is created in the repository of `checkout`: a
    /// git that lists its worktrees dies on one another git is still adding
    /// ("failed to read …/commondir"), and our reads take that for none.
    static func creationLock(for checkout: String) -> NSLock {
        let repository = GitRepositoryLayout.resolve(worktreeRoot: checkout).commonDirectory ?? checkout.realPath ?? checkout
        return creationLocks.withLock { locks in
            let lock = locks[repository] ?? NSLock()
            locks[repository] = lock
            return lock
        }
    }

    /// Create a worktree for the given branch. Auto-detects existing vs new branch.
    /// Returns (path, nil) on success or (nil, errorMessage) on failure.
    /// Both inputs can come from a `nirux://new-worktree` URL, so they are
    /// validated here rather than trusted: `repoRoot` must be the top level
    /// of a git work tree, `branch` a valid branch name (a leading "-" would
    /// otherwise be parsed as a git option), and an existing directory is
    /// only reused when git lists it as a worktree of the repo on `branch`.
    /// `repoRoot` may be a linked worktree: the new one still goes next to
    /// the main checkout (see `mainWorktreeRoot(of:)`), but git runs in
    /// `repoRoot`, so a new branch starts from its HEAD.
    ///
    /// With `newBranchFrom` (a ⌘N task), `branch` must be new (see
    /// `newBranchProblem`), so an agent is never handed work that already
    /// exists. It starts from that start point (a full ref name, or `HEAD`)
    /// without tracking it: the agent pushes it under its own name. When git
    /// fails after creating the worktree (a failing post-checkout hook), the
    /// worktree is returned along with git's error; when it fails after
    /// creating only the branch, the branch is deleted, so a retry can use
    /// the name. The other modes never return both a path and an error.
    ///
    /// With `newBranchStartPoint` (the `nirux-worktree` skill), a branch that
    /// exists nowhere starts there instead of at `repoRoot`'s HEAD, without
    /// tracking it; one that exists, here or on a remote, opens as without.
    static func create(
        branch: String, repoRoot: String, newBranchFrom startPoint: String? = nil, newBranchStartPoint: String? = nil
    ) -> (path: String?, error: String?) {
        let result = createCheckout(branch: branch, repoRoot: repoRoot, newBranchFrom: startPoint, newBranchStartPoint: newBranchStartPoint)
        return (result.checkout?.path, result.error)
    }

    /// Keep the repository Git identified while creating or validating the checkout.
    static func createCheckout(
        branch: String, repoRoot: String, newBranchFrom startPoint: String? = nil, newBranchStartPoint: String? = nil
    ) -> (checkout: FolderIdentity?, error: String?) {
        if let problem = repositoryTopLevelProblem(repoRoot) {
            return (nil, problem)
        }
        guard isValidBranchName(branch, repoRoot: repoRoot) else {
            return (nil, "Invalid branch name: \(branch)")
        }
        // Before the wait: HEAD may move meanwhile.
        let head = commitID(of: "HEAD", in: repoRoot)
        let startPoint = startPoint.map { commitID(of: $0, in: repoRoot) ?? $0 }
        let newBranchStartPoint = newBranchStartPoint.map { commitID(of: $0, in: repoRoot) ?? $0 }
        let creation = creationLock(for: repoRoot)
        guard creation.lock(before: Date(timeIntervalSinceNow: creationPatience)) else { return (nil, creationUnderWay) }
        defer { creation.unlock() }
        var startCommit: String?
        if let startPoint {
            let start = newBranchStart(branch, from: startPoint, repoRoot: repoRoot)
            guard let commit = start.commit else { return (nil, start.problem) }
            startCommit = commit
        }

        let (mainRoot, commonDir) = mainCheckout(of: repoRoot)
        let worktreePath = siblingPath(for: branch, mainCheckout: mainRoot)

        // A branch is checked out in one worktree at most: open that one,
        // wherever it is (older versions named a worktree made from another
        // one `repo.feat-a.feat-b`). Not the main checkout (listed first) or
        // the requesting one, though: a second agent there would share its
        // files and replace its handover.
        let worktrees = list(repoRoot: repoRoot)
        if let index = worktrees.firstIndex(where: { $0.branch == branch }) {
            if index == 0 {
                return (nil, "\(branch) is already checked out in the main checkout")
            }
            if worktrees[index].path.realPath == repoRoot.realPath {
                return (nil, "\(branch) is already checked out in \(repoRoot)")
            }
            let existing = worktrees[index].path
            if let reusable = reusableWorktree(existing, branch: branch, requester: repoRoot, worktrees: worktrees) {
                ensureExcluded(HandoverFile.filenames, repoRoot: repoRoot)
                return (reusable, nil)
            }
            if FileManager.default.fileExists(atPath: existing) {
                return (nil, "\(existing) is listed for \(branch) but can’t be reused from \(repoRoot)")
            }
            // Its folder is gone: `worktree add` below reports it.
        }

        // Any other directory at the target path would get a handover and
        // an agent ("a/b" and "a-b" share a folder name).
        if FileManager.default.fileExists(atPath: worktreePath) {
            guard let resolved = worktreePath.realPath,
                  let other = worktrees.first(where: { $0.path.realPath == resolved })
            else {
                return (nil, "\(worktreePath) already exists and is not a worktree of \(mainRoot)")
            }
            return (nil, "\(worktreePath) already exists on \(other.branch ?? "a detached HEAD"), not \(branch)")
        }

        let existing = existingBranch(branch, repoRoot: repoRoot)
        let branchExists = existing.local
        let remoteBranchExists = existing.remote

        // --quiet: no "Preparing worktree" line ahead of an error, which
        // would come first in what the user is shown.
        let args: [String]
        if let startCommit {
            args = ["worktree", "add", "--quiet", "--no-track", "-b", branch, worktreePath, startCommit]
        } else if branchExists {
            args = ["worktree", "add", "--quiet", worktreePath, branch]
        } else if remoteBranchExists {
            args = ["worktree", "add", "--quiet", "--track", "-b", branch, worktreePath, "origin/\(branch)"]
        } else if let newBranchStartPoint {
            guard let commit = commitID(of: newBranchStartPoint, in: repoRoot) else {
                return (nil, "\(newBranchStartPoint) isn’t a commit of \(repoRoot)")
            }
            startCommit = commit
            args = ["worktree", "add", "--quiet", "--no-track", "-b", branch, worktreePath, commit]
        } else {
            // HEAD by name unless it moved: git gives a branch started from a
            // commit no upstream (`branch.autoSetupMerge`).
            let moved = head.flatMap { $0 == commitID(of: "HEAD", in: repoRoot) ? nil : $0 }
            args = ["worktree", "add", "--quiet", "-b", branch, worktreePath] + (moved.map { [$0] } ?? [])
        }

        func checkout(at path: String) -> FolderIdentity {
            // A post-checkout hook can move or replace the checkout before git returns.
            if let commonDir, GitRepositoryLayout.resolve(worktreeRoot: path).commonDirectory == commonDir {
                return FolderIdentity(path: path, commonDir: commonDir, topLevel: path)
            }
            return FolderIdentity.identify(path, timeout: FolderIdentity.backgroundRoutingTimeout)
                ?? FolderIdentity(path: path, commonDir: nil, topLevel: nil)
        }
        let result = gitRunFull(args, cwd: repoRoot)
        if result.status == 0 {
            ensureExcluded(HandoverFile.filenames, repoRoot: repoRoot)
            return (checkout(at: worktreePath), nil)
        }
        let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = msg.isEmpty ? "git worktree add failed" : msg
        guard let startCommit else { return (nil, error) }
        let kept = afterFailedNewBranch(branch, at: worktreePath, from: startCommit, repoRoot: repoRoot, error: error)
        // A worktree git left behind gets a handover too.
        if kept.path != nil { ensureExcluded(HandoverFile.filenames, repoRoot: repoRoot) }
        return (kept.path.map(checkout), kept.error)
    }

    /// Whether `branch` exists locally, else on a remote (`*/<branch>`):
    /// `create` then opens it rather than making a new one.
    static func existingBranch(_ branch: String, repoRoot: String) -> (local: Bool, remote: Bool) {
        let local = !gitRun(["branch", "--list", branch], cwd: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let remote = !local && !gitRun(["branch", "-r", "--list", "*/\(branch)"], cwd: repoRoot)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (local, remote)
    }

    struct Branch: Equatable, Sendable {
        let name: String
        /// Only on origin: its worktree tracks `origin/<name>`.
        let isRemote: Bool
    }

    /// The branches no worktree has checked out, most recent first: local
    /// ones, then origin's that have no local branch of that name.
    static func branchesWithoutWorktree(repoRoot: String, worktrees: [WorktreeEntry]) -> [Branch] {
        let refs = gitRun(
            ["for-each-ref", "--sort=-committerdate", "--format=%(refname)", "refs/heads", "refs/remotes/origin"],
            cwd: repoRoot
        ).split(separator: "\n").map(String.init)
        let local = refs.compactMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : nil }
        let remote = refs.compactMap { $0.hasPrefix("refs/remotes/origin/") ? String($0.dropFirst("refs/remotes/origin/".count)) : nil }
        let checkedOut = Set(worktrees.compactMap(\.branch))
        let localNames = Set(local)
        return local.filter { !checkedOut.contains($0) }.map { Branch(name: $0, isRemote: false) }
            + remote.filter { $0 != "HEAD" && !localNames.contains($0) && !checkedOut.contains($0) }
                .map { Branch(name: $0, isRemote: true) }
    }

    struct WorktreeEntry {
        let path: String
        let branch: String?  // nil for detached HEAD
        /// `git worktree lock`: prune and remove leave it alone.
        var isLocked = false
    }

    /// List existing worktrees for the repo at the given root, as git
    /// registers them: one whose folder is gone stays listed until it is
    /// pruned.
    static func list(repoRoot: String, timeout: TimeInterval = defaultTimeout) -> [WorktreeEntry] {
        let output = gitRunFull(["worktree", "list", "--porcelain"], cwd: repoRoot, timeout: timeout).stdout
        // One block per worktree, its lines in any order.
        return output.components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n").map(String.init)
            guard let path = lines.first(where: { $0.hasPrefix("worktree ") })?.dropFirst("worktree ".count) else {
                return nil
            }
            let branch = lines.first { $0.hasPrefix("branch refs/heads/") }?.dropFirst("branch refs/heads/".count)
            return WorktreeEntry(
                path: String(path),
                branch: branch.map(String.init),
                isLocked: lines.contains { $0 == "locked" || $0.hasPrefix("locked ") }
            )
        }
    }

    /// A linked worktree checkout has `.git` as a *file* (gitdir pointer)
    /// rather than a directory. Cheap filesystem check — no git invocation.
    static func isLinkedWorktree(at path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDirectory) else { return false }
        return !isDirectory.boolValue
    }

    /// Detect the git repo root from a path
    static func repoRoot(at path: String, timeout: TimeInterval = mainThreadTimeout) -> String? {
        let output = gitRunFull(["rev-parse", "--show-toplevel"], cwd: path, timeout: timeout)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return output.isEmpty ? nil : output
    }

    /// Nil when `path` is the top level of a git work tree; otherwise why
    /// not, keeping git's own message (e.g. its safe.directory advice).
    static func repositoryTopLevelProblem(_ path: String) -> String? {
        let notTopLevel = "Not the top level of a git repository: \(path)"
        guard path.hasPrefix("/"), let resolved = path.realPath else { return notTopLevel }
        let result = gitRunFull(["rev-parse", "--show-toplevel"], cwd: resolved)
        let topLevel = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !topLevel.isEmpty else {
            let gitError = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return gitError.isEmpty ? notTopLevel : gitError
        }
        return topLevel.realPath == resolved ? nil : notTopLevel
    }

    /// The main checkout of the repository `repoRoot` is a work tree of:
    /// `repoRoot` itself, or the folder its linked worktrees hang off. New
    /// worktrees are placed and named after it, so one created from inside
    /// `repo.feat-a` is `repo.feat-b`, not `repo.feat-a.feat-b`. Resolved
    /// with realpath. Falls back to `repoRoot` when git can't tell where the
    /// main checkout is: a bare repository, a separate git dir, a submodule.
    static func mainWorktreeRoot(of repoRoot: String) -> String {
        mainCheckout(of: repoRoot).root
    }

    private static func mainCheckout(of repoRoot: String) -> (root: String, commonDir: String?) {
        let root = repoRoot.realPath ?? repoRoot
        guard let dirs = absoluteGitPaths(["--git-dir", "--git-common-dir"], in: repoRoot),
              let commonDir = dirs[1].realPath else { return (root, nil) }
        let fallback = (root, commonDir)
        guard dirs[0].realPath != commonDir else { return fallback }
        // git's own rule (worktree.c, get_main_worktree): the common git
        // dir without its trailing "/.git".
        guard (dirs[1] as NSString).lastPathComponent == ".git",
              let candidate = (dirs[1] as NSString).deletingLastPathComponent.realPath
        else { return fallback }
        // A bare repository kept in a ".git" folder has no work tree above
        // it: only trust the parent if git sees it as the top level of a
        // work tree sharing this very common dir…
        guard let paths = absoluteGitPaths(["--show-toplevel", "--git-common-dir"], in: candidate),
              paths[0].realPath == candidate,
              paths[1].realPath == commonDir
        else { return fallback }
        // …and that lists `repoRoot` as one of its worktrees: a ".git" file
        // with a crafted `commondir` can tie any folder to another repository.
        guard list(repoRoot: candidate).contains(where: { $0.path.realPath == root }) else {
            return fallback
        }
        return (candidate, commonDir)
    }

    /// `path` resolved, if the agent can be handed the worktree git lists
    /// there for `branch`. Checked on the folder itself, since an entry not
    /// pruned yet can outlive its folder or have it replaced: it must be a
    /// linked worktree of this repository with `branch` checked out. And git
    /// must know `requester` as a checkout of the repository, not just as a
    /// folder whose `.git` file points into it.
    private static func reusableWorktree(
        _ path: String, branch: String, requester: String, worktrees: [WorktreeEntry]
    ) -> FolderIdentity? {
        guard let resolved = path.realPath,
              let requesterPath = requester.realPath,
              let own = absoluteGitPaths(["--git-dir", "--git-common-dir"], in: requester),
              let commonDir = own[1].realPath,
              let target = absoluteGitPaths(["--show-toplevel", "--git-dir", "--git-common-dir"], in: resolved),
              target[0].realPath == resolved,
              target[2].realPath == commonDir,
              let targetGitDir = target[1].realPath,
              (targetGitDir as NSString).deletingLastPathComponent == commonDir + "/worktrees",
              gitRunFull(["symbolic-ref", "-q", "HEAD"], cwd: resolved).stdout
                  .trimmingCharacters(in: .newlines) == "refs/heads/\(branch)"
        else { return nil }
        // git lists the main checkout first, except for a separate git dir or
        // a submodule: their common dir is not a ".git" folder.
        let requesterIsKnown = worktrees.contains { $0.path.realPath == requesterPath }
            || (own[0].realPath == commonDir && (commonDir as NSString).lastPathComponent != ".git")
        return requesterIsKnown ? FolderIdentity(path: resolved, commonDir: commonDir, topLevel: resolved) : nil
    }

    static func isValidBranchName(_ branch: String, repoRoot: String) -> Bool {
        guard !branch.isEmpty, !branch.hasPrefix("-") else { return false }
        return gitRunFull(["check-ref-format", "refs/heads/\(branch)"], cwd: repoRoot).status == 0
    }

    /// The branch checked out at `path`, when `path` is itself the top of a
    /// checkout rather than a folder inside another repository. Nil for a
    /// detached HEAD, a folder that isn't a checkout, or a failed read.
    /// Runs git, so call it off the main thread.
    static func currentBranch(at path: String) -> String? {
        let result = gitRunFull(
            ["rev-parse", "--show-toplevel", "--symbolic-full-name", "HEAD"],
            cwd: path,
            timeout: branchReadTimeout
        )
        // `--short` would print "heads/x" when a tag is also named x.
        let lines = result.stdout.split(separator: "\n").map(String.init)
        let branchPrefix = "refs/heads/"
        guard result.status == 0, lines.count == 2,
              isSameDirectory(lines[0], path),
              lines[1].hasPrefix(branchPrefix)
        else { return nil }
        let branch = String(lines[1].dropFirst(branchPrefix.count))
        return branch.isEmpty ? nil : branch
    }

    // MARK: - Helpers

    /// Compares file identity, so symlinks (/tmp vs /private/tmp) and case
    /// differences on a case-insensitive volume don't matter.
    private static func isSameDirectory(_ first: String, _ second: String) -> Bool {
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let firstID = try? URL(fileURLWithPath: first).resourceValues(forKeys: keys).fileResourceIdentifier,
              let secondID = try? URL(fileURLWithPath: second).resourceValues(forKeys: keys).fileResourceIdentifier
        else { return false }
        return firstID.isEqual(secondID)
    }

    static func gitRun(_ args: [String], cwd: String) -> String {
        return gitRunFull(args, cwd: cwd).stdout
    }

    /// `git rev-parse --path-format=absolute <queries>`: one absolute path
    /// per query, or nil (including for a path containing a newline).
    static func absoluteGitPaths(
        _ queries: [String], in directory: String, timeout: TimeInterval = defaultTimeout
    ) -> [String]? {
        absolutePaths(gitRunFull(absolutePathsArguments(queries), cwd: directory, timeout: timeout), count: queries.count)
    }

    static func absolutePathsArguments(_ queries: [String]) -> [String] {
        ["rev-parse", "--path-format=absolute"] + queries
    }

    /// The `count` paths of `absolutePathsArguments`' answer, nil unless
    /// git gave them all.
    static func absolutePaths(_ result: GitResult, count: Int) -> [String]? {
        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard result.status == 0, lines.last == "" else { return nil }
        let paths = Array(lines.dropLast())
        guard paths.count == count, paths.allSatisfy({ $0.hasPrefix("/") }) else { return nil }
        return paths
    }

    /// `repoRoot(at:)` runs on the main thread, which this blocks.
    private static let mainThreadTimeout: TimeInterval = 5
    /// A branch read is instant; past this, git is stuck and the session
    /// simply goes unnamed.
    private static let branchReadTimeout: TimeInterval = 5
    /// A last resort, not an expected outcome: killing `worktree add`
    /// mid-checkout leaves a half-made worktree behind, and draining both
    /// pipes already keeps large output from wedging git.
    private static let defaultTimeout: TimeInterval = 3600

    /// Runs git with both pipes drained while it runs, so large output
    /// cannot fill a pipe and wedge git before it exits.
    static func gitRunFull(
        _ args: [String],
        cwd: String,
        gitPath: String = "/usr/bin/git",
        timeout: TimeInterval = defaultTimeout,
        environment: [String: String] = [:]
    ) -> GitResult {
        gitAnswer(args, cwd: cwd, gitPath: gitPath, timeout: timeout, environment: environment) ?? GitResult(
            status: 1,
            stdout: "",
            stderr: "git could not start or timed out after \(String(format: "%g", timeout))s"
        )
    }

    /// `gitRunFull`, nil when git couldn't start or ran past `timeout`.
    static func gitAnswer(
        _ args: [String],
        cwd: String,
        gitPath: String = "/usr/bin/git",
        timeout: TimeInterval = defaultTimeout,
        environment: [String: String] = [:]
    ) -> GitResult? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return GitResult(status: 1, stdout: "", stderr: "No such directory: \(cwd)")
        }
        guard let result = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: gitPath),
            arguments: args,
            currentDirectoryURL: URL(fileURLWithPath: cwd),
            environment: environment,
            timeout: timeout,
            captureStandardError: true
        ) else { return nil }
        return GitResult(
            status: result.terminationStatus,
            stdout: String(data: result.standardOutput, encoding: .utf8) ?? "",
            stderr: String(data: result.standardError, encoding: .utf8) ?? ""
        )
    }
}
