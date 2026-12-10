import Darwin
import Foundation
import os

struct GitIdentity: Hashable, Sendable {
    let repositoryRoot: String
    /// The root with every link resolved, as `git worktree list` gives a
    /// worktree's (a symlinked folder, /var for /private/var); the root as
    /// it is when it can't be resolved. Derived: out of equality and
    /// hashing, so a resolution that changes or fails once changes no
    /// context (`WorkspaceState` would read its pull request again).
    let resolvedRepositoryRoot: String
    let head: String?
    /// Changed or untracked files, Nirux's handovers and Claude Code's
    /// local settings aside (`WorktreeCleanup.isDisposable`). An untracked
    /// folder counts whatever it holds: `.claude/` with only the local
    /// settings in it too.
    let isDirty: Bool
    /// Derived, excluded from equality and hashing: false only when a status
    /// scan proved there are no unstaged working-tree changes to tracked files
    /// (including disposable ones), so `git diff --shortstat` is guaranteed empty.
    let hasTrackedDiff: Bool

    init(
        repositoryRoot: String,
        resolvedRepositoryRoot: String? = nil,
        head: String?,
        isDirty: Bool = false,
        hasTrackedDiff: Bool = true
    ) {
        self.repositoryRoot = repositoryRoot
        self.resolvedRepositoryRoot = resolvedRepositoryRoot ?? repositoryRoot
        self.head = head
        self.isDirty = isDirty
        self.hasTrackedDiff = hasTrackedDiff
    }

    static func == (lhs: GitIdentity, rhs: GitIdentity) -> Bool {
        lhs.repositoryRoot == rhs.repositoryRoot && lhs.head == rhs.head && lhs.isDirty == rhs.isDirty
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(repositoryRoot)
        hasher.combine(head)
        hasher.combine(isDirty)
    }
}

enum UpstreamRepositoryObservation: Hashable, Sendable {
    case repository(GitHubRepository)
    case absent
    case failure

    var repository: GitHubRepository? {
        guard case .repository(let repository) = self else { return nil }
        return repository
    }
}

struct GitContext: Hashable, Sendable {
    /// "HEAD" on a detached HEAD.
    let branch: String
    /// The branch's name; nil on a detached HEAD.
    var branchName: String? { branch == "HEAD" ? nil : branch }
    let identity: GitIdentity
    let upstreamRepositoryObservation: UpstreamRepositoryObservation
    var upstreamRepository: GitHubRepository? { upstreamRepositoryObservation.repository }

    init(
        branch: String,
        identity: GitIdentity,
        upstreamRepository: GitHubRepository? = nil
    ) {
        self.branch = branch
        self.identity = identity
        self.upstreamRepositoryObservation = upstreamRepository.map {
            .repository($0)
        } ?? .absent
    }

    init(
        branch: String,
        identity: GitIdentity,
        upstreamRepositoryObservation: UpstreamRepositoryObservation
    ) {
        self.branch = branch
        self.identity = identity
        self.upstreamRepositoryObservation = upstreamRepositoryObservation
    }
}

enum GitContextDetectionResult: Equatable, Sendable {
    case observed(GitContext)
    case notRepository
    case failure
}

enum GitDetect {
    /// Background reads must never write the repository: without this,
    /// `git status` refreshes `.git/index` as a side effect, which contends
    /// with the user's own git commands and wakes the FSEvents watcher that
    /// triggered the read in the first place.
    static let readOnlyEnvironment = ["GIT_OPTIONAL_LOCKS": "0"]

    /// What moves the repository, its configs or its refs away from where
    /// the reader looks: with any of them set, git reads the checkout.
    private static let movingVariables = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM",
        "GIT_NAMESPACE", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"
    ]

    /// Whether none of them is set (`isSet`: in this process's environment).
    static func environmentLeavesGitAlone(isSet: (String) -> Bool = { getenv($0) != nil }) -> Bool {
        !movingVariables.contains(where: isSet)
    }

    /// Whether `git status --porcelain=v1 -z --no-renames` lists anything
    /// but Nirux's handover and Claude Code's local settings, at the top
    /// level or in `startFolder` (relative to it): alone, they don't keep a
    /// merged pull request from showing. Read as bytes and decoded
    /// leniently: without `-z` git quotes a name with a space or an accent,
    /// and a name that isn't UTF-8 must not fail the read.
    static func isDirty(status: Data, startFolder: String? = nil) -> Bool {
        let folders: Set<String> = startFolder.map { [$0] } ?? []
        var isDirty = false
        // Stops at the first other entry.
        WorktreeCleanup.scanStatus(status) { entry in
            isDirty = !WorktreeCleanup.isDisposable(entry, startFolders: folders)
            return !isDirty
        }
        return isDirty
    }

    /// Whether the checkout at `path` changes tracked files, read now: a
    /// workspace's context may be seconds old. Untracked files don't count,
    /// in a submodule neither, nor Nirux's handover at the top. Nil when git
    /// can't say.
    static func hasTrackedChanges(at path: String, gitPath: String = "/usr/bin/git", timeout: TimeInterval = 30) -> Bool? {
        guard let status = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: gitPath),
            arguments: ["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=no", "--ignore-submodules=untracked"],
            currentDirectoryURL: URL(fileURLWithPath: path),
            environment: readOnlyEnvironment,
            timeout: timeout
        ), status.terminationStatus == 0 else { return nil }
        return isDirty(status: status.standardOutput)
    }

    /// The commits of HEAD no remote-tracking branch has: how many, and the newest's committer time. Nil when git
    /// can't say, the checkout knows no remote, or its branch's upstream is gone (merged and pruned: its commits may
    /// be squashed on the base).
    static func unpushedCommits(
        at path: String, gitPath: String = "/usr/bin/git", timeout: TimeInterval = 30
    ) -> (count: Int, newest: TimeInterval?)? {
        guard let remotes = gitOutput(arguments: ["for-each-ref", "--count=1", "refs/remotes"], at: path, gitPath: gitPath, timeout: timeout),
              remotes.terminationStatus == 0, !remotes.standardOutput.isEmpty,
              let branches = gitOutput(
                  arguments: ["for-each-ref", "--format=%(HEAD)%(upstream:track)", "refs/heads"], at: path, gitPath: gitPath, timeout: timeout
              ),
              branches.terminationStatus == 0,
              !branches.standardOutput.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("*") && $0.contains("[gone]") }),
              let result = gitOutput(arguments: ["log", "--format=%ct", "HEAD", "--not", "--remotes"], at: path, gitPath: gitPath, timeout: timeout),
              result.terminationStatus == 0
        else { return nil }
        let times = result.standardOutput.split(whereSeparator: \.isNewline).compactMap { TimeInterval(String($0)) }
        return (times.count, times.first)
    }

    static func changedFilesAtHead(
        in context: GitContext, startFolder: String,
        readFiles: (GitContext, String) -> [WorktreeCleanup.StatusEntry]? = changedFiles(in:startFolder:)
    ) -> [WorktreeCleanup.StatusEntry]? {
        guard let files = readFiles(context, startFolder), head(at: startFolder) == context.identity.head else { return nil }
        return files
    }

    static func changedFiles(in context: GitContext, startFolder: String) -> [WorktreeCleanup.StatusEntry]? {
        let root = context.identity.resolvedRepositoryRoot
        guard let status = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all"],
            currentDirectoryURL: URL(fileURLWithPath: root), environment: readOnlyEnvironment, timeout: 5
        ), status.terminationStatus == 0 else { return nil }
        let folders = Set([relativeStartFolder(startFolder, in: root)].compactMap { $0 })
        var changes: [WorktreeCleanup.StatusEntry] = []
        WorktreeCleanup.scanStatus(status.standardOutput) { entry in
            if !WorktreeCleanup.isDisposable(entry, startFolders: folders) { changes.append(entry) }
            return true
        }
        return changes
    }

    /// A closed or squash-merged PR's head was pushed even if its remote branch has been pruned.
    static func localCommitCount(at path: String, head: String, pushedHead: String?) -> Int? {
        var revisions = [head, "--not", "--remotes"]
        if let pushedHead {
            guard [40, 64].contains(pushedHead.count), pushedHead.allSatisfy(\.isHexDigit) else { return nil }
            revisions.append(pushedHead)
        }
        guard let result = gitOutput(arguments: ["rev-list", "--count"] + revisions, at: path, gitPath: "/usr/bin/git", timeout: 5),
              result.terminationStatus == 0 else { return nil }
        return Int(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The checkout's HEAD commit, lowercased, read now; nil when git can't
    /// say.
    static func head(at path: String, gitPath: String = "/usr/bin/git", timeout: TimeInterval = 30) -> String? {
        guard let result = gitOutput(arguments: ["rev-parse", "--verify", "HEAD"], at: path, gitPath: gitPath, timeout: timeout),
              result.terminationStatus == 0
        else { return nil }
        let head = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? nil : head.lowercased()
    }

    /// `startFolder`: the folder the workspace started in (its `cwd`), the
    /// one Clean Up asks about too, whichever column is focused.
    static func context(at path: String, startFolder: String? = nil) -> GitContext? {
        guard case .observed(let context) = observe(at: path, startFolder: startFolder) else { return nil }
        return context
    }

    static func observe(
        at path: String,
        startFolder startFolderPath: String? = nil,
        gitPath: String = "/usr/bin/git",
        timeout: TimeInterval = 30
    ) -> GitContextDetectionResult {
        let workingDirectory = URL(fileURLWithPath: path).standardizedFileURL.path
        var dirInfo = stat()
        guard stat(workingDirectory, &dirInfo) == 0,
              (dirInfo.st_mode & S_IFMT) == S_IFDIR else { return .failure }

        if gitPath == "/usr/bin/git", environmentLeavesGitAlone() {
            if let fast = fastObserve(at: workingDirectory, startFolderPath: startFolderPath, timeout: timeout) {
                return fast
            }
        }

        guard let rootResult = gitOutput(
            arguments: ["rev-parse", "--show-toplevel"],
            at: workingDirectory,
            gitPath: gitPath,
            timeout: timeout
        ) else { return .failure }
        guard rootResult.terminationStatus == 0 else {
            return containsGitMetadata(at: workingDirectory) ? .failure : .notRepository
        }
        let repositoryRoot = rootResult.standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !repositoryRoot.isEmpty else { return .failure }

        guard let branchResult = gitOutput(
            arguments: ["symbolic-ref", "--quiet", "--short", "HEAD"],
            at: workingDirectory,
            gitPath: gitPath,
            timeout: timeout
        ) else { return .failure }
        let branch: String
        if branchResult.terminationStatus == 0 {
            branch = branchResult.standardOutput
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !branch.isEmpty else { return .failure }
        } else if branchResult.terminationStatus == 1 {
            branch = "HEAD"
        } else {
            return .failure
        }

        guard let headResult = gitOutput(
            arguments: ["rev-parse", "--verify", "HEAD"],
            at: workingDirectory,
            gitPath: gitPath,
            timeout: timeout
        ) else { return .failure }
        let head: String?
        if headResult.terminationStatus == 0 {
            let resolvedHead = headResult.standardOutput
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !resolvedHead.isEmpty else { return .failure }
            head = resolvedHead
        } else {
            guard branch != "HEAD",
                  let branchReference = gitOutput(
                      arguments: ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"],
                      at: workingDirectory,
                      gitPath: gitPath,
                      timeout: timeout
                  ), branchReference.terminationStatus == 1
            else { return .failure }
            head = nil
        }

        guard let status = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: gitPath),
            arguments: ["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=normal"],
            currentDirectoryURL: URL(fileURLWithPath: workingDirectory),
            environment: readOnlyEnvironment,
            timeout: timeout
        ), status.terminationStatus == 0 else { return .failure }
        let canonicalRepositoryRoot = URL(
            fileURLWithPath: repositoryRoot
        ).standardizedFileURL.path
        let resolvedRepositoryRoot = repositoryRoot.realPath
        let startFolder = relativeStartFolder(startFolderPath, in: resolvedRepositoryRoot)
        return .observed(GitContext(
            branch: branch,
            identity: GitIdentity(
                repositoryRoot: canonicalRepositoryRoot,
                resolvedRepositoryRoot: resolvedRepositoryRoot ?? canonicalRepositoryRoot,
                head: head,
                isDirty: Self.isDirty(status: status.standardOutput, startFolder: startFolder)
            ),
            upstreamRepositoryObservation: upstreamRepositoryObservation(
                at: canonicalRepositoryRoot,
                branch: branch,
                gitPath: gitPath,
                timeout: timeout
            )
        ))
    }

    static func upstreamRepositoryObservation(
        at repositoryRoot: String,
        branch: String,
        gitPath: String = "/usr/bin/git",
        timeout: TimeInterval = 30
    ) -> UpstreamRepositoryObservation {
        if gitPath == "/usr/bin/git", environmentLeavesGitAlone() {
            if let cached = fastUpstreamRepository(
                at: repositoryRoot,
                branch: branch,
                gitPath: gitPath,
                timeout: timeout
            ) {
                return cached
            }
        }
        return upstreamRepositoryObservationViaGit(
            at: repositoryRoot,
            branch: branch,
            gitPath: gitPath,
            timeout: timeout
        )
    }

    private static func upstreamRepositoryObservationViaGit(
        at repositoryRoot: String,
        branch: String,
        gitPath: String,
        timeout: TimeInterval
    ) -> UpstreamRepositoryObservation {
        guard let remoteResult = gitOutput(
            arguments: ["for-each-ref", "--format=%(push:remotename)", "refs/heads/\(branch)"],
            at: repositoryRoot,
            gitPath: gitPath,
            timeout: timeout
        ) else { return .failure }
        guard remoteResult.terminationStatus == 0 else { return .failure }
        let remote = remoteResult.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty, remote != "." else { return .absent }
        guard let remoteURLResult = gitOutput(
            arguments: ["remote", "get-url", "--push", remote],
            at: repositoryRoot,
            gitPath: gitPath,
            timeout: timeout
        ) else { return .failure }
        guard remoteURLResult.terminationStatus == 0 else { return .failure }
        guard let repository = GitHubRepository(remoteURL: remoteURLResult.standardOutput)
        else { return .absent }
        return .repository(repository)
    }

    /// Four gits at a time; one past 3 s gives its place up.
    static let workers = BoundedWorkQueue(label: "nirux.git-detect", width: 4, patience: 3)

    static func runLimited<T: Sendable>(
        _ work: @escaping @Sendable () -> T,
        completion: @escaping @MainActor @Sendable (T) -> Void
    ) {
        workers.async {
            let result = work()
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private struct ObserveCoalesceKey: Hashable, Sendable {
        let path: String
        let startFolder: String?
    }

    private static let observations = SharedReads<ObserveCoalesceKey, GitContextDetectionResult>(on: workers)

    /// `startFolder` is required: a workspace's observations must all pass
    /// its `cwd`, or their contexts (`isDirty`) disagree and the pull
    /// request found for one is dropped as stale.
    static func contextAsync(
        at path: String,
        startFolder: String?,
        completion: @escaping @MainActor @Sendable (GitContextDetectionResult) -> Void
    ) {
        observations.read(
            ObserveCoalesceKey(path: path, startFolder: startFolder),
            { observe(at: path, startFolder: startFolder) },
            completion: completion
        )
    }

    /// Where a task's handover and local settings get written: the folder
    /// its agent starts in, relative to the work tree at `root` (both real).
    private static func relativeStartFolder(_ path: String?, in root: String?) -> String? {
        guard let root, let folder = path?.realPath, folder.hasPrefix(root + "/") else { return nil }
        return String(folder.dropFirst(root.count + 1))
    }

    private static func fastObserve(
        at workingDirectory: String,
        startFolderPath: String?,
        timeout: TimeInterval
    ) -> GitContextDetectionResult? {
        let foundRoot: String
        switch workTree(of: workingDirectory) {
        case .root(let root): foundRoot = root
        case .noRepository: return .notRepository
        case .leftToGit: return nil
        }
        // The root as the git path gives it: links resolved, then standardized (/var, not /private/var).
        let layout = GitRepositoryLayout.resolve(worktreeRoot: foundRoot)
        let resolvedRepositoryRoot = layout.worktreeRoot
        let canonicalRepositoryRoot = URL(fileURLWithPath: resolvedRepositoryRoot).standardizedFileURL.path
        guard let commonDir = layout.commonDirectory else { return nil }
        let config = parsedRepoConfig(commonDirectory: commonDir)
        if config.layoutNeedsGit { return nil }

        guard let status = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["status", "--porcelain=v2", "--branch", "--no-ahead-behind", "-z", "--no-renames", "--untracked-files=normal"],
            currentDirectoryURL: URL(fileURLWithPath: workingDirectory),
            environment: readOnlyEnvironment,
            timeout: timeout
        ) else { return .failure }
        guard status.terminationStatus == 0 else { return nil }

        let startFolder = relativeStartFolder(startFolderPath, in: resolvedRepositoryRoot)
        guard let parsed = parsePorcelainV2(status.standardOutput, startFolder: startFolder) else {
            return nil
        }
        if parsed.branch != "HEAD", hasAmbiguousShortName(parsed.branch, layout: layout) {
            return nil
        }
        let upstream: UpstreamRepositoryObservation
        if parsed.branch == "HEAD" || parsed.head == nil {
            upstream = .absent
        } else if let fastUpstream = fastUpstreamRepository(
                      layout: layout,
                      config: config,
                      repositoryRoot: canonicalRepositoryRoot,
                      branch: parsed.branch,
                      gitPath: "/usr/bin/git",
                      timeout: timeout
                  ) {
            upstream = fastUpstream
        } else {
            upstream = upstreamRepositoryObservationViaGit(
                at: canonicalRepositoryRoot,
                branch: parsed.branch,
                gitPath: "/usr/bin/git",
                timeout: timeout
            )
        }
        return .observed(GitContext(
            branch: parsed.branch,
            identity: GitIdentity(
                repositoryRoot: canonicalRepositoryRoot,
                resolvedRepositoryRoot: resolvedRepositoryRoot,
                head: parsed.head,
                isDirty: parsed.isDirty,
                hasTrackedDiff: parsed.hasTrackedDiff
            ),
            upstreamRepositoryObservation: upstream
        ))
    }

    private struct PorcelainV2Summary {
        let branch: String
        let head: String?
        let isDirty: Bool
        let hasTrackedDiff: Bool
    }

    private static func parsePorcelainV2(_ data: Data, startFolder: String?) -> PorcelainV2Summary? {
        let folders: Set<String> = startFolder.map { [$0] } ?? []
        var branch: String?
        var head: String?
        var sawHead = false
        var isDirty = false
        var hasTrackedDiff = false
        var skipNext = false

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var start = 0
            while start < count {
                let end: Int
                if let nul = memchr(base + start, 0, count - start) {
                    end = UnsafePointer(nul.assumingMemoryBound(to: UInt8.self)) - base
                } else {
                    end = count
                }
                let len = end - start
                let rec = base + start
                start = end < count ? end + 1 : count
                guard len > 0 else { continue }
                if skipNext {
                    skipNext = false
                    continue
                }
                let kind = rec[0]
                if kind == 0x23 { // '#'
                    if len > 13, memcmp(rec, "# branch.oid ", 13) == 0 {
                        sawHead = true
                        let valueLen = len - 13
                        if valueLen == 9, memcmp(rec + 13, "(initial)", 9) == 0 {
                            head = nil
                        } else if valueLen > 0 {
                            head = String(decoding: UnsafeBufferPointer(start: rec + 13, count: valueLen), as: UTF8.self)
                        }
                    } else if len > 14, memcmp(rec, "# branch.head ", 14) == 0 {
                        let valueLen = len - 14
                        if valueLen == 10, memcmp(rec + 14, "(detached)", 10) == 0 {
                            branch = "HEAD"
                        } else {
                            // A name that isn't UTF-8 stays nil: git's own read fails on it.
                            branch = String(bytes: UnsafeBufferPointer(start: rec + 14, count: valueLen), encoding: .utf8)
                        }
                    }
                    continue
                }
                if kind == 0x21 { continue } // '!' ignored
                if kind == 0x3F { // '?' untracked: "? <path>"
                    guard !isDirty else { continue }
                    guard len > 2, rec[1] == 0x20 else {
                        isDirty = true
                        continue
                    }
                    let path = String(decoding: UnsafeBufferPointer(start: rec + 2, count: len - 2), as: UTF8.self)
                    if !WorktreeCleanup.isDisposable(WorktreeCleanup.StatusEntry(code: "??", path: path), startFolders: folders) {
                        isDirty = true
                    }
                    continue
                }
                if kind == 0x31 { // '1' ordinary: 8 spaces before path
                    guard len > 4, rec[1] == 0x20 else {
                        isDirty = true
                        hasTrackedDiff = true
                        continue
                    }
                    let x = rec[2] == 0x2E ? UInt8(0x20) : rec[2]
                    let y = rec[3] == 0x2E ? UInt8(0x20) : rec[3]
                    if y != 0x20 { hasTrackedDiff = true }
                    guard !isDirty else { continue }
                    if let pathStart = indexAfterSpaces(rec, length: len, count: 8), pathStart < len {
                        let codeBytes = [x, y]
                        let code = String(decoding: codeBytes, as: UTF8.self)
                        let path = String(decoding: UnsafeBufferPointer(start: rec + pathStart, count: len - pathStart), as: UTF8.self)
                        if !WorktreeCleanup.isDisposable(WorktreeCleanup.StatusEntry(code: code, path: path), startFolders: folders) {
                            isDirty = true
                        }
                    } else {
                        isDirty = true
                    }
                    continue
                }
                if kind == 0x32 { // '2' rename/copy: followed by origPath
                    skipNext = true
                    isDirty = true
                    if len > 3, rec[3] != 0x2E { hasTrackedDiff = true }
                    continue
                }
                // 'u' unmerged or unexpected record
                isDirty = true
                hasTrackedDiff = true
                if sawHead, branch != nil { break }
            }
        }
        // "(null)": HEAD names a ref outside refs/heads (a tag, a remote branch), which git shortens.
        guard sawHead, let branch, !branch.isEmpty, branch != "(null)" else { return nil }
        return PorcelainV2Summary(branch: branch, head: head, isDirty: isDirty, hasTrackedDiff: hasTrackedDiff)
    }

    /// Whether git shortens `refs/heads/<branch>` to `heads/<branch>`: a ref
    /// of that name at the top, under refs/ or under refs/tags/, loose or
    /// packed, makes the short name ambiguous.
    private static func hasAmbiguousShortName(_ branch: String, layout: GitRepositoryLayout) -> Bool {
        guard let commonDirectory = layout.commonDirectory else { return true }
        let names = [branch, "refs/" + branch, "refs/tags/" + branch]
        var info = stat()
        for folder in Set([layout.gitDirectory ?? commonDirectory, commonDirectory]) {
            if names.contains(where: { lstat(folder + "/" + $0, &info) == 0 }) { return true }
        }
        let packedPath = commonDirectory + "/packed-refs"
        guard lstat(packedPath, &info) == 0 else { return false }
        // Larger than this, git searches it.
        let limit = 8 << 20
        guard var packed = ProjectMemory.readData(packedPath, limit: limit + 1), packed.count <= limit else { return true }
        if packed.last != 0x0A { packed.append(0x0A) }
        return names.dropFirst().contains { packed.range(of: Data((" " + $0 + "\n").utf8)) != nil }
    }

    private static func indexAfterSpaces(_ ptr: UnsafePointer<UInt8>, length: Int, count target: Int) -> Int? {
        var found = 0
        var i = 0
        while i < length {
            if ptr[i] == 0x20 {
                found += 1
                if found == target { return i + 1 }
            }
            i += 1
        }
        return nil
    }

    private enum WorkTreeSearch {
        case root(String)
        case noRepository
        case leftToGit
    }

    /// The folder git takes for `directory`'s work tree: git walks up the
    /// real path, stops at a mount point, takes a `.git` file as it is and
    /// a `.git` folder only when it holds a repository. Left to git where
    /// it may decide otherwise: a `.git` folder that doesn't look whole, a
    /// folder that is a git directory itself, a mount point.
    private static func workTree(of directory: String) -> WorkTreeSearch {
        guard var current = directory.realPath else { return .leftToGit }
        var device: dev_t?
        var info = stat()
        while true {
            guard lstat(current, &info) == 0, device == nil || device == info.st_dev else { return .leftToGit }
            device = info.st_dev
            let folder = current == "/" ? "" : current
            // Through a link; one that leads nowhere is skipped, as git does.
            if stat(folder + "/.git", &info) == 0 {
                switch info.st_mode & S_IFMT {
                case S_IFREG: return .root(current)
                case S_IFDIR where holdsRepository(folder + "/.git"): return .root(current)
                default: return .leftToGit
                }
            }
            if lstat(folder + "/HEAD", &info) == 0 { return .leftToGit }
            guard current != "/", let slash = current.lastIndex(of: "/") else { return .noRepository }
            current = slash == current.startIndex ? "/" : String(current[..<slash])
        }
    }

    /// What git checks before taking a folder for a repository: a HEAD
    /// naming a branch or a commit, objects and refs. A common directory
    /// named elsewhere is left to git.
    private static func holdsRepository(_ folder: String) -> Bool {
        var info = stat()
        guard access(folder + "/objects", X_OK) == 0, access(folder + "/refs", X_OK) == 0,
              lstat(folder + "/commondir", &info) != 0,
              lstat(folder + "/HEAD", &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let head = ProjectMemory.readData(folder + "/HEAD", limit: 255)
        else { return false }
        let commit = head.prefix(40)
        return head.starts(with: Data("ref: refs/".utf8))
            || commit.count == 40 && commit.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) }
    }

    private struct ParsedRepoConfig: Sendable {
        var pushDefault: String?
        var branchRemote: [String: String] = [:]
        var branchPushRemote: [String: String] = [:]
        var remoteURL: [String: String] = [:]
        var remotePushURL: [String: String] = [:]
        var requiresGitFallback = false
        /// A layout the reader doesn't know (a set work tree, a bare
        /// repository, refs not kept in files): git reads the checkout.
        var layoutNeedsGit = false
        var includesFiles = false
    }

    private struct RepoConfigCacheEntry: Sendable {
        let stamp: FileStamp?
        let parsed: ParsedRepoConfig
    }

    struct ConfigCheck: Sendable {
        let stamp: FileStamp?
        /// Says nothing of remotes, branches or URLs.
        let simple: Bool
        let includesFiles: Bool
    }

    private struct UpstreamCacheKey: Hashable, Sendable {
        let commonDirectory: String
        let branch: String
        let commonStamp: FileStamp?
        let worktreeStamp: FileStamp?
        let outerStamps: [FileStamp?]
    }

    private static let repoConfigCache = OSAllocatedUnfairLock(initialState: [String: RepoConfigCacheEntry]())
    private static let configCheckCache = OSAllocatedUnfairLock(initialState: [String: ConfigCheck]())
    private static let upstreamFallbackCache = OSAllocatedUnfairLock(initialState: [UpstreamCacheKey: UpstreamRepositoryObservation]())

    private static func fastUpstreamRepository(
        at repositoryRoot: String,
        branch: String,
        gitPath: String,
        timeout: TimeInterval
    ) -> UpstreamRepositoryObservation? {
        if branch == "HEAD" { return .absent }
        let layout = GitRepositoryLayout.resolve(worktreeRoot: repositoryRoot)
        guard let commonDir = layout.commonDirectory else { return nil }
        var refInfo = stat()
        if lstat(commonDir + "/refs/heads/" + branch, &refInfo) != 0 {
            return nil
        }
        let config = parsedRepoConfig(commonDirectory: commonDir)
        return fastUpstreamRepository(
            layout: layout,
            config: config,
            repositoryRoot: repositoryRoot,
            branch: branch,
            gitPath: gitPath,
            timeout: timeout
        )
    }

    private static func fastUpstreamRepository(
        layout: GitRepositoryLayout,
        config: ParsedRepoConfig,
        repositoryRoot: String,
        branch: String,
        gitPath: String,
        timeout: TimeInterval
    ) -> UpstreamRepositoryObservation? {
        guard let commonDir = layout.commonDirectory else { return nil }
        let worktreeConfig = layout.gitDirectory.map { configCheck(at: $0 + "/config.worktree") }
        let worktreeStamp = worktreeConfig?.stamp
        let outer = outerConfigPaths().map(configCheck)
        if !config.requiresGitFallback,
           worktreeStamp == nil,
           outer.allSatisfy(\.simple) {
            let remote = config.branchPushRemote[branch] ?? config.pushDefault ?? config.branchRemote[branch]
            guard let remote, !remote.isEmpty, remote != "." else { return .absent }
            if let url = config.remotePushURL[remote] ?? config.remoteURL[remote] {
                return GitHubRepository(remoteURL: url).map { .repository($0) } ?? .absent
            }
        }
        let key = UpstreamCacheKey(
            commonDirectory: commonDir,
            branch: branch,
            commonStamp: FileStamp(following: commonDir + "/config"),
            worktreeStamp: worktreeStamp,
            outerStamps: outer.map(\.stamp)
        )
        // A file a config includes can change while the configs don't: git's answer isn't kept then.
        let keeps = !config.includesFiles && !(outer + [worktreeConfig].compactMap { $0 }).contains(where: \.includesFiles)
        if keeps, let hit = upstreamFallbackCache.withLock({ $0[key] }) {
            return hit
        }
        let observed = upstreamRepositoryObservationViaGit(
            at: repositoryRoot,
            branch: branch,
            gitPath: gitPath,
            timeout: timeout
        )
        if keeps, observed != .failure {
            upstreamFallbackCache.withLock { cache in
                if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
                cache[key] = observed
            }
        }
        return observed
    }

    /// The config files git reads besides the repository's: the user's,
    /// the system's, and the one Apple's git keeps in its developer folder,
    /// for each folder it may run from.
    private static func outerConfigPaths() -> [String] {
        let home = getenv("HOME").map { String(cString: $0) }
        let xdg = getenv("XDG_CONFIG_HOME").map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        let selected = realpath("/var/db/xcode_select_link", nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
        let developerFolders = [
            getenv("DEVELOPER_DIR").map { String(cString: $0) }, selected,
            "/Library/Developer/CommandLineTools", "/Applications/Xcode.app/Contents/Developer"
        ]
        let paths = [home.map { $0 + "/.gitconfig" }, (xdg ?? home.map { $0 + "/.config" }).map { $0 + "/git/config" }, "/etc/gitconfig"]
            + developerFolders.map { $0.map { $0 + "/usr/share/git-core/gitconfig" } }
        var seen = Set<String>()
        return paths.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    /// Whether a config besides the repository's leaves the push remote to
    /// the repository's (`simple`), and whether it includes other files (an
    /// unreadable one may).
    static func configCheck(at path: String) -> ConfigCheck {
        guard let stamp = FileStamp(following: path) else {
            return ConfigCheck(stamp: nil, simple: true, includesFiles: false)
        }
        if let cached = configCheckCache.withLock({ $0[path] }), cached.stamp == stamp {
            return cached
        }
        let entry: ConfigCheck
        // A larger one is git's to read.
        let limit = 256 * 1024
        if let data = ProjectMemory.readData(path, limit: limit + 1), data.count <= limit {
            let lower = String(decoding: data, as: UTF8.self).lowercased()
            let includesFiles = lower.contains("[include")
            let simple = !includesFiles
                && !lower.contains("insteadof")
                && !lower.contains("pushdefault")
                && !lower.contains("[remote")
                && !lower.contains("[branch")
            entry = ConfigCheck(stamp: stamp, simple: simple, includesFiles: includesFiles)
        } else {
            entry = ConfigCheck(stamp: stamp, simple: false, includesFiles: true)
        }
        configCheckCache.withLock { cache in
            if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
            cache[path] = entry
        }
        return entry
    }

    private static func parsedRepoConfig(commonDirectory: String) -> ParsedRepoConfig {
        let path = commonDirectory + "/config"
        let stamp = FileStamp(following: path)
        if let cached = repoConfigCache.withLock({ $0[path] }), cached.stamp == stamp {
            return cached.parsed
        }
        let parsed = parseGitConfig(atPath: path, stamp: stamp)
        repoConfigCache.withLock { cache in
            if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
            cache[path] = RepoConfigCacheEntry(stamp: stamp, parsed: parsed)
        }
        return parsed
    }

    private static func parseGitConfig(atPath path: String, stamp: FileStamp?) -> ParsedRepoConfig {
        var result = ParsedRepoConfig()
        guard stamp != nil else { return result }
        let limit = 512 * 1024
        guard let data = ProjectMemory.readData(path, limit: limit + 1), data.count <= limit,
              let entries = configEntries(data)
        else {
            result.requiresGitFallback = true
            result.layoutNeedsGit = true
            result.includesFiles = true
            return result
        }
        /// A key alone is true; a value other than these may be.
        func isFalse(_ value: [UInt8]?) -> Bool {
            value.map { ["false", "no", "off", "0", ""].contains(String(decoding: $0, as: UTF8.self).lowercased()) } ?? false
        }
        for entry in entries {
            let value = entry.value.flatMap { String(bytes: $0, encoding: .utf8) }
            // A name that isn't UTF-8 is never looked up.
            let name = entry.subsection.flatMap { String(bytes: $0, encoding: .utf8) }
            switch (entry.section, entry.subsection == nil, entry.key) {
            case ("include", _, _), ("includeif", _, _):
                result.includesFiles = true
                result.requiresGitFallback = true
            case ("url", _, _):
                result.requiresGitFallback = true
            // `[branch.name]` is the old spelling of a subsection.
            case (let section, _, _) where section.contains("."):
                result.requiresGitFallback = true
            case ("core", true, "worktree"):
                result.layoutNeedsGit = true
            case ("core", true, "bare") where !isFalse(entry.value):
                result.layoutNeedsGit = true
            case ("extensions", true, "worktreeconfig") where !isFalse(entry.value):
                result.requiresGitFallback = true
            case ("extensions", true, "refstorage") where value != "files":
                result.layoutNeedsGit = true
            case ("remote", true, "pushdefault"), ("remote", false, "url"), ("remote", false, "pushurl"),
                 ("branch", false, "remote"), ("branch", false, "pushremote"):
                // An empty value resets a list or names no remote, and before
                // git 2.45 an unquoted tab or lone CR in a value reads as a
                // space: git's to read, whatever its version.
                guard let value, !value.isEmpty, !value.utf8.contains(where: { $0 == 0x09 || $0 == 0x0D }) else {
                    result.requiresGitFallback = true
                    continue
                }
                switch (entry.key, name) {
                case ("pushdefault", _): result.pushDefault = value
                case ("url", let name?): result.remoteURL[name] = result.remoteURL[name] ?? value
                case ("pushurl", let name?): result.remotePushURL[name] = result.remotePushURL[name] ?? value
                case ("remote", let name?): result.branchRemote[name] = value
                case ("pushremote", let name?): result.branchPushRemote[name] = value
                default: break
                }
            default:
                break
            }
        }
        if result.layoutNeedsGit { result.requiresGitFallback = true }
        return result
    }

    struct ConfigEntry: Equatable {
        /// Lowercased, as the key.
        let section: String
        let subsection: [UInt8]?
        let key: String
        /// Nil for a key alone.
        let value: [UInt8]?
    }

    /// A config file's settings as git's `config.c` reads them; nil where
    /// git reports a bad line, and for a NUL byte, which ends git's value
    /// early.
    static func configEntries(_ data: Data) -> [ConfigEntry]? {
        let bytes = [UInt8](data)
        guard !bytes.contains(0) else { return nil }
        // git skips a whole byte order mark, and fails on part of one.
        var at = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        if at == 0, bytes.first == 0xEF { return nil }
        var atEnd = false
        func next() -> UInt8 {
            guard at < bytes.count else {
                atEnd = true
                return 0x0A
            }
            let byte = bytes[at]
            at += 1
            if byte == 0x0D, at < bytes.count, bytes[at] == 0x0A {
                at += 1
                return 0x0A
            }
            return byte
        }
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
        func isAlpha(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
        func isKeyByte(_ byte: UInt8) -> Bool { isAlpha(byte) || (0x30...0x39).contains(byte) || byte == 0x2D }
        func lowered(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }

        func header() -> (section: String, subsection: [UInt8]?)? {
            var section: [UInt8] = []
            while true {
                var byte = next()
                if atEnd { return nil }
                if byte == 0x5D { return section.isEmpty ? nil : (String(decoding: section, as: UTF8.self), nil) }
                guard isSpace(byte) else {
                    guard isKeyByte(byte) || byte == 0x2E else { return nil }
                    section.append(lowered(byte))
                    continue
                }
                repeat {
                    if byte == 0x0A { return nil }
                    byte = next()
                } while isSpace(byte)
                guard byte == 0x22, !section.isEmpty else { return nil }
                var subsection: [UInt8] = []
                while true {
                    byte = next()
                    if byte == 0x0A { return nil }
                    if byte == 0x22 { break }
                    if byte == 0x5C {
                        byte = next()
                        if byte == 0x0A { return nil }
                    }
                    subsection.append(byte)
                }
                return next() == 0x5D ? (String(decoding: section, as: UTF8.self), subsection) : nil
            }
        }

        func value() -> [UInt8]? {
            var value: [UInt8] = []
            var isQuoted = false
            var isComment = false
            var keptLength = 0
            while true {
                var byte = next()
                if byte == 0x0A {
                    guard !isQuoted else { return nil }
                    if keptLength > 0 { value.removeSubrange(keptLength...) }
                    return value
                }
                if isComment { continue }
                if isSpace(byte), !isQuoted {
                    if keptLength == 0 { keptLength = value.count }
                    if !value.isEmpty { value.append(byte) }
                    continue
                }
                if !isQuoted, byte == 0x23 || byte == 0x3B {
                    isComment = true
                    continue
                }
                keptLength = 0
                if byte == 0x5C {
                    byte = next()
                    switch byte {
                    case 0x0A: continue
                    case 0x74: byte = 0x09
                    case 0x62: byte = 0x08
                    case 0x6E: byte = 0x0A
                    case 0x5C, 0x22: break
                    default: return nil
                    }
                } else if byte == 0x22 {
                    isQuoted.toggle()
                    continue
                }
                value.append(byte)
            }
        }

        var entries: [ConfigEntry] = []
        var section: (section: String, subsection: [UInt8]?)?
        var isComment = false
        while true {
            var byte = next()
            if byte == 0x0A {
                if atEnd { return entries }
                isComment = false
                continue
            }
            if isComment || isSpace(byte) { continue }
            if byte == 0x23 || byte == 0x3B {
                isComment = true
                continue
            }
            if byte == 0x5B {
                guard let header = header() else { return nil }
                section = header
                continue
            }
            // A key before any section is git's to make sense of.
            guard isAlpha(byte), let section else { return nil }
            var key = [lowered(byte)]
            byte = next()
            while !atEnd, isKeyByte(byte) {
                key.append(lowered(byte))
                byte = next()
            }
            while byte == 0x20 || byte == 0x09 { byte = next() }
            let read: [UInt8]?
            if byte == 0x0A {
                read = nil
            } else {
                guard byte == 0x3D, let value = value() else { return nil }
                read = value
            }
            entries.append(ConfigEntry(section: section.section, subsection: section.subsection, key: String(decoding: key, as: UTF8.self), value: read))
        }
    }

    private struct CommandOutput {
        let standardOutput: String
        let terminationStatus: Int32
    }

    private static func gitOutput(
        arguments: [String],
        at path: String,
        gitPath: String,
        timeout: TimeInterval
    ) -> CommandOutput? {
        guard let result = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: gitPath),
            arguments: arguments,
            currentDirectoryURL: URL(fileURLWithPath: path),
            environment: readOnlyEnvironment,
            timeout: timeout
        ), let output = String(data: result.standardOutput, encoding: .utf8)
        else { return nil }
        return CommandOutput(
            standardOutput: output,
            terminationStatus: result.terminationStatus
        )
    }

    private static func containsGitMetadata(at path: String) -> Bool {
        var directory = URL(fileURLWithPath: path).standardizedFileURL
        while true {
            if FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(".git").path
            ) {
                return true
            }
            // NSURL-backed URL (before macOS 26) gives "/.." as the parent of "/".
            let parent = directory.deletingLastPathComponent()
            guard directory.path != "/", parent.path != directory.path else { return false }
            directory = parent
        }
    }
}
