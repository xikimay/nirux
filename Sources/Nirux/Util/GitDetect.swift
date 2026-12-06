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
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM",
        "GIT_NAMESPACE", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"
    ]

    private static var environmentLeavesGitAlone: Bool {
        movingVariables.allSatisfy { getenv($0) == nil }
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

        if gitPath == "/usr/bin/git", environmentLeavesGitAlone {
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
        // A task's handover and local settings get written where its agent
        // starts.
        let startFolder = startFolderPath?.realPath.flatMap { folder -> String? in
            guard let root = resolvedRepositoryRoot, folder.hasPrefix(root + "/") else { return nil }
            return String(folder.dropFirst(root.count + 1))
        }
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
        if gitPath == "/usr/bin/git", environmentLeavesGitAlone {
            if let cached = fastUpstreamRepository(
                at: repositoryRoot,
                branch: branch,
                isUnborn: false,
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

    private static let gitWorkerQueue = DispatchQueue(
        label: "nirux.git-detect",
        qos: .utility,
        attributes: .concurrent
    )

    private struct LimiterState {
        var running = 0
        var pending: [@Sendable () -> Void] = []
    }

    private static let gitMaxConcurrency = 4
    private static let gitLimiter = OSAllocatedUnfairLock(initialState: LimiterState())

    private static func scheduleGitWork(_ work: @escaping @Sendable () -> Void) {
        let shouldStart = gitLimiter.withLock { state -> Bool in
            if state.running < gitMaxConcurrency {
                state.running += 1
                return true
            }
            state.pending.append(work)
            return false
        }
        guard shouldStart else { return }
        gitWorkerQueue.async {
            var current: (@Sendable () -> Void)? = work
            while let job = current {
                job()
                current = gitLimiter.withLock { state in
                    if state.pending.isEmpty {
                        state.running -= 1
                        return nil
                    }
                    return state.pending.removeFirst()
                }
            }
        }
    }

    static func runLimited<T: Sendable>(
        _ work: @escaping @Sendable () -> T,
        completion: @escaping @MainActor @Sendable (T) -> Void
    ) {
        scheduleGitWork {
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

    private static let inFlightObservations = OSAllocatedUnfairLock(
        initialState: [ObserveCoalesceKey: [@MainActor @Sendable (GitContextDetectionResult) -> Void]]()
    )

    /// `startFolder` is required: a workspace's observations must all pass
    /// its `cwd`, or their contexts (`isDirty`) disagree and the pull
    /// request found for one is dropped as stale.
    static func contextAsync(
        at path: String,
        startFolder: String?,
        completion: @escaping @MainActor @Sendable (GitContextDetectionResult) -> Void
    ) {
        let key = ObserveCoalesceKey(path: path, startFolder: startFolder)
        let shouldLaunch = inFlightObservations.withLock { map -> Bool in
            if map[key] != nil {
                map[key]!.append(completion)
                return false
            }
            map[key] = [completion]
            return true
        }
        guard shouldLaunch else { return }
        scheduleGitWork {
            let callbacks = inFlightObservations.withLock { $0.removeValue(forKey: key) ?? [] }
            let result = observe(at: path, startFolder: startFolder)
            DispatchQueue.main.async {
                for cb in callbacks { cb(result) }
            }
        }
    }

    private static func fastObserve(
        at workingDirectory: String,
        startFolderPath: String?,
        timeout: TimeInterval
    ) -> GitContextDetectionResult? {
        guard let foundRoot = findGitRoot(containing: workingDirectory) else {
            return .notRepository
        }
        let remainder = workingDirectory.dropFirst(foundRoot.count)
        if remainder == "/.git" || remainder.hasPrefix("/.git/") {
            return nil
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
            arguments: ["status", "--porcelain=v2", "--branch", "-z", "--no-renames", "--untracked-files=normal"],
            currentDirectoryURL: URL(fileURLWithPath: workingDirectory),
            environment: readOnlyEnvironment,
            timeout: timeout
        ) else { return .failure }
        guard status.terminationStatus == 0 else { return nil }

        let startFolder = startFolderPath?.realPath.flatMap { folder -> String? in
            guard folder.hasPrefix(resolvedRepositoryRoot + "/") else { return nil }
            return String(folder.dropFirst(resolvedRepositoryRoot.count + 1))
        }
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
                        } else if valueLen > 0 {
                            branch = String(decoding: UnsafeBufferPointer(start: rec + 14, count: valueLen), as: UTF8.self)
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
        guard sawHead, let branch, !branch.isEmpty else { return nil }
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
        guard let packed = ProjectMemory.readText(packedPath, limit: 8 << 20) else { return true }
        let lines = packed.hasSuffix("\n") ? packed : packed + "\n"
        return names.dropFirst().contains { lines.contains(" " + $0 + "\n") }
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

    private static func findGitRoot(containing directory: String) -> String? {
        var current = directory
        while true {
            var info = stat()
            let dotGit = current == "/" ? "/.git" : current + "/.git"
            if lstat(dotGit, &info) == 0 {
                return current
            }
            if current == "/" { return nil }
            guard let slash = current.lastIndex(of: "/") else { return nil }
            current = slash == current.startIndex ? "/" : String(current[..<slash])
        }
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
        isUnborn: Bool,
        gitPath: String,
        timeout: TimeInterval
    ) -> UpstreamRepositoryObservation? {
        if branch == "HEAD" || isUnborn { return .absent }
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
        guard let text = ProjectMemory.readText(path, limit: 512 * 1024) else {
            result.requiresGitFallback = true
            result.layoutNeedsGit = true
            return result
        }
        // Wherever the parse below stops.
        result.includesFiles = text.range(of: "[include", options: .caseInsensitive) != nil
        var section = ""
        var subsection: String?
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            if trimmed.hasSuffix("\\") {
                result.requiresGitFallback = true
                return result
            }
            if trimmed.hasPrefix("[") {
                guard let close = trimmed.lastIndex(of: "]") else {
                    result.requiresGitFallback = true
                    return result
                }
                let header = trimmed[trimmed.index(after: trimmed.startIndex)..<close]
                if let quoteStart = header.firstIndex(of: "\"") {
                    section = header[..<quoteStart].trimmingCharacters(in: .whitespaces).lowercased()
                    let afterQuote = header[header.index(after: quoteStart)...]
                    guard let quoteEnd = afterQuote.lastIndex(of: "\"") else {
                        result.requiresGitFallback = true
                        return result
                    }
                    subsection = unescapeGitConfig(afterQuote[..<quoteEnd])
                } else {
                    section = header.trimmingCharacters(in: .whitespaces).lowercased()
                    subsection = nil
                }
                // `[branch.name]` is the old spelling of a subsection.
                if section == "include" || section == "includeif" || section == "url" || section.contains(".") {
                    result.requiresGitFallback = true
                }
                continue
            }
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let rawValue = trimmed[trimmed.index(after: eq)...]
            guard let value = parseGitConfigValue(rawValue) else {
                result.requiresGitFallback = true
                return result
            }
            switch section {
            case "core":
                if key == "worktree" || (key == "bare" && value.lowercased() == "true") {
                    result.layoutNeedsGit = true
                    result.requiresGitFallback = true
                }
            case "extensions":
                if key == "worktreeconfig" && value.lowercased() == "true" {
                    result.requiresGitFallback = true
                } else if key == "refstorage" && value.lowercased() != "files" {
                    result.layoutNeedsGit = true
                    result.requiresGitFallback = true
                }
            case "remote":
                if let name = subsection {
                    if key == "url", result.remoteURL[name] == nil {
                        result.remoteURL[name] = value
                    } else if key == "pushurl", result.remotePushURL[name] == nil {
                        result.remotePushURL[name] = value
                    }
                } else if key == "pushdefault" {
                    result.pushDefault = value
                }
            case "branch":
                if let name = subsection {
                    if key == "remote" {
                        result.branchRemote[name] = value
                    } else if key == "pushremote" {
                        result.branchPushRemote[name] = value
                    }
                }
            default:
                break
            }
        }
        return result
    }

    private static func unescapeGitConfig(_ slice: Substring) -> String {
        guard slice.contains("\\") else { return String(slice) }
        var out = ""
        out.reserveCapacity(slice.count)
        var escaped = false
        for ch in slice {
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func parseGitConfigValue(_ raw: Substring) -> String? {
        var out = ""
        var inQuotes = false
        var escaped = false
        var trailingWhitespace = ""
        var started = false
        for ch in raw {
            if escaped {
                switch ch {
                case "\\", "\"": out.append(ch)
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "b": out.append("\u{08}")
                default: return nil
                }
                escaped = false
                started = true
                trailingWhitespace.removeAll(keepingCapacity: true)
            } else if ch == "\\" {
                if !trailingWhitespace.isEmpty { out.append(trailingWhitespace); trailingWhitespace.removeAll(keepingCapacity: true) }
                escaped = true
                started = true
            } else if ch == "\"" {
                if !trailingWhitespace.isEmpty { out.append(trailingWhitespace); trailingWhitespace.removeAll(keepingCapacity: true) }
                inQuotes.toggle()
                started = true
            } else if !inQuotes, ch == "#" || ch == ";" {
                break
            } else if !inQuotes, ch == " " || ch == "\t" {
                if started { trailingWhitespace.append(ch) }
            } else {
                if !trailingWhitespace.isEmpty { out.append(trailingWhitespace); trailingWhitespace.removeAll(keepingCapacity: true) }
                out.append(ch)
                started = true
            }
        }
        return (inQuotes || escaped) ? nil : out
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
