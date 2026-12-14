import Foundation

/// Removes a linked git worktree whose pull request is merged: its folder
/// and its local branch (Nirux closes the workspaces open in it first). It
/// never merges, pushes or fetches, and never touches the remote branch.
/// Every check is required:
/// - GitHub reports the branch's pull request MERGED. Its state decides,
///   not git ancestry, so a squash merge counts; an open one blocks.
/// - The branch tip is that pull request's head, or an ancestor of it: no
///   local commit is missing from what was merged.
/// - Nothing uncommitted or untracked, except disposable files (see
///   `isDisposable`); no edit hidden from `git status` (skip-worktree,
///   assume-unchanged).
/// - No other worktree inside it, and it is not locked.
/// Ignored files are not a reason to refuse, but `git worktree remove`
/// deletes them: everything but build output goes to the Trash first.
/// Runs git and gh: call it off the main thread.
enum WorktreeCleanup {
    /// The handovers Nirux writes, one per agent, in the folder the agent
    /// starts in: the top level, or a task's subfolder.
    static let handoverNames = Set(HandoverFile.filenames)
    /// Claude Code's local settings, in the folder it runs in.
    static let localSettingsPath = ".claude/settings.local.json"

    /// Ignored folders (or files) a build or an install recreates. They are
    /// deleted with the worktree; any other ignored entry goes to the Trash.
    static let regenerableNames: Set<String> = [
        ".build", ".swiftpm", "DerivedData", "build", "dist", "node_modules", "target", ".next",
        ".gradle", "Pods", "__pycache__", ".pytest_cache", ".mypy_cache", ".venv", "coverage", ".DS_Store"
    ]

    struct Tools: Sendable {
        var gitPath = "/usr/bin/git"
        /// Nil when the GitHub CLI isn't installed.
        var ghPath: String?
        /// Added to the environment of every git and gh run.
        var environment: [String: String] = [:]
        /// For reads and gh: past it, the check fails.
        var timeout: TimeInterval = 60
        /// For the git commands that delete: killing `git worktree remove`
        /// midway would leave half a worktree, so only a wedged git hits it.
        var writeTimeout: TimeInterval = 3600
        /// The state directory whose Branch Review files a deleted branch's
        /// review is deleted from. Nil leaves reviews alone.
        var reviewStateDirectory: URL?
        /// Moves a folder to the Trash and returns where it went.
        var trash: @Sendable (URL) throws -> URL = { url in
            var trashed: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            return (trashed as URL?) ?? url
        }

        /// The system git, the installed GitHub CLI and Nirux's state directory.
        static var installed: Tools {
            Tools(
                ghPath: GitHub.CLI.installedPath(),
                reviewStateDirectory: Persistence.stateDirectory
            )
        }

        /// Reads never take optional locks (`git status` would rewrite the
        /// index, and gh runs git to find the repository).
        var runEnvironment: [String: String] {
            GitDetect.readOnlyEnvironment.merging(environment) { _, override in override }
        }
    }

    struct PullRequest: Equatable, Sendable {
        let number: Int
        let state: GitHub.PullRequestState
        let headOid: String
        let url: String
    }

    /// A linked worktree as git sees it. Paths are relative to its top level.
    struct Worktree: Equatable, Sendable {
        /// Top level, resolved with realpath.
        let path: String
        /// Where git runs to remove it: the main checkout, or the bare
        /// repository, listed first by `git worktree list`.
        let mainCheckout: String
        /// The repository's common git folder, resolved with realpath:
        /// what Branch Review files a branch's review under.
        let commonDirectory: String
        /// Nil on a detached HEAD.
        let branch: String?
        /// Nil on a branch without commits.
        let tip: String?
        let isLocked: Bool
        /// `git status` entries that block the cleanup, in words, e.g.
        /// "Sources/a.swift (modified)".
        let changes: [String]
        /// Tracked files on disk that `git status` doesn't look at
        /// (skip-worktree, assume-unchanged): their edits would go unseen.
        let hiddenFiles: [String]
        /// Other worktrees of the repository inside this one (Claude Code
        /// makes its own under `.claude/worktrees`): the folder would take
        /// them along.
        let nestedWorktrees: [String]
        /// Disposable files present and untracked.
        let untrackedDisposable: [String]
        /// Tracked disposable files modified in the folder alone (" M"), or
        /// a committed symlink Nirux replaced with its handover (" T"): the
        /// copy goes to the Trash, then git writes the committed version
        /// back so that `git worktree remove` finds nothing changed.
        let modifiedDisposable: [String]
        /// Tracked disposable files deleted from the folder alone (" D"):
        /// git writes the committed version back.
        let deletedDisposable: [String]
        /// Ignored files and folders, as `git ls-files --directory` groups them.
        let ignoredEntries: [String]
        /// The ignored entries that are build output: a `regenerableNames`
        /// name an ignore pattern matches itself. (git also groups a folder
        /// whose files are all ignored, e.g. `target/` holding `*.secret`.)
        let buildOutput: [String]
        /// Folders below the top level that agents of its workspaces started
        /// in, relative to it: a handover or local settings there is
        /// Nirux's too.
        var startFolders: [String] = []

        var repositoryName: String {
            let name = (mainCheckout as NSString).lastPathComponent
            return name.hasSuffix(".git") ? String(name.dropLast(4)) : name
        }

        var folderName: String { (path as NSString).lastPathComponent }

        /// What goes to the Trash before the folder is removed; the build
        /// output is deleted with it.
        var leftovers: [String] {
            let deleted = Set(buildOutput)
            return (untrackedDisposable + modifiedDisposable + ignoredEntries.filter { !deleted.contains($0) }).sorted()
        }

        /// What git writes back from the index once the leftovers are gone.
        var restoredFiles: [String] { (modifiedDisposable + deletedDisposable).sorted() }

        /// `buildOutput` with one name's copies folded: ".DS_Store ×12".
        var buildOutputSummary: [String] {
            let names = buildOutput.map { entry -> String in
                let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
                return (trimmed as NSString).lastPathComponent + (entry.hasSuffix("/") ? "/" : "")
            }
            var counts: [String: Int] = [:]
            for name in names { counts[name, default: 0] += 1 }
            var seen: Set<String> = []
            return zip(buildOutput, names).compactMap { entry, name in
                guard let count = counts[name], count > 1 else { return entry }
                return seen.insert(name).inserted ? "\(name) ×\(count)" : nil
            }
        }

        /// Whether the folder is the one `GitWorktree.create` makes for
        /// `branch`. One named for another branch may be a base that moves
        /// from branch to branch, with a plan of its own in its handover.
        var folderMatchesBranch: Bool {
            guard let branch else { return false }
            return folderName == "\(repositoryName).\(branch.replacingOccurrences(of: "/", with: "-"))"
        }
    }

    struct Report: Equatable, Sendable {
        let worktree: Worktree
        let pullRequest: PullRequest?
        /// Why it can't be cleaned up; empty when it can.
        let problems: [String]
        /// Its pull request is open or closed, or it has none: "PR #12
        /// open", "no pull request". Not a failure: nothing to clean up yet.
        var notMerged: String?
        /// `pullRequest` merged with the branch's tip in it: the branch's
        /// work is in, whatever else keeps the clean-up from going.
        var mergedHoldsTip = false

        var plan: Plan? {
            guard problems.isEmpty, let branch = worktree.branch, let tip = worktree.tip,
                  let pullRequest, pullRequest.state == .merged
            else { return nil }
            return Plan(worktree: worktree, branch: branch, tip: tip, pullRequest: pullRequest)
        }
    }

    /// Everything checked, ready for `execute`.
    struct Plan: Equatable, Sendable {
        let worktree: Worktree
        let branch: String
        let tip: String
        let pullRequest: PullRequest
    }

    enum Inspection: Equatable, Sendable {
        /// The folder is gone: only the workspace is left to close.
        case folderMissing
        /// Not a linked worktree (main checkout, plain folder, submodule…),
        /// or git couldn't read it.
        case unavailable(String)
        case inspected(Report)
    }

    /// A handover or Claude Code's local settings where they get written:
    /// in the folder an agent starts in, the top level or one of
    /// `startFolders` (relative to it). Anywhere else, a file of that name
    /// is someone's (a test fixture, say).
    static func isDisposablePath(_ path: String, startFolders: Set<String> = []) -> Bool {
        let folder: String
        if handoverNames.contains((path as NSString).lastPathComponent) {
            folder = (path as NSString).deletingLastPathComponent
        } else if path == localSettingsPath {
            folder = ""
        } else if path.hasSuffix("/" + localSettingsPath) {
            folder = String(path.dropLast(localSettingsPath.count + 1))
        } else {
            return false
        }
        return folder.isEmpty || startFolders.contains(folder)
    }

    /// A `git status` entry the cleanup clears instead of refusing: a
    /// disposable file untracked, or tracked and changed in the folder
    /// alone, the index still holding the commit's version. A repository
    /// that committed a handover gets a new one written over it in every
    /// worktree, which `info/exclude` can't hide. A staged change is
    /// someone's work.
    static func isDisposable(_ entry: StatusEntry, startFolders: Set<String> = []) -> Bool {
        ["??", " M", " T", " D"].contains(entry.code) && isDisposablePath(entry.path, startFolders: startFolders)
    }

    static func isRegenerable(_ entry: String) -> Bool {
        let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
        return regenerableNames.contains((trimmed as NSString).lastPathComponent)
    }

    // MARK: - Inspection

    /// `agentFolders`: where agents of its workspaces started, absolute
    /// (see `Worktree.startFolders`).
    static func inspect(path: String, agentFolders: [String] = [], tools: Tools = .installed) -> Inspection {
        let worktree: Worktree
        switch readWorktree(at: path, agentFolders: agentFolders, tools: tools) {
        case .folderMissing: return .folderMissing
        case .unavailable(let reason): return .unavailable(reason)
        case .worktree(let read): worktree = read
        }
        var problems = localProblems(worktree)
        guard let branch = worktree.branch, let tip = worktree.tip else {
            return .inspected(Report(worktree: worktree, pullRequest: nil, problems: problems))
        }
        let lookup = pullRequestLookup(branch: branch, tip: tip, worktree: worktree, tools: tools)
        problems += lookup.problems
        return .inspected(Report(
            worktree: worktree, pullRequest: lookup.pullRequest, problems: problems, notMerged: lookup.notMerged,
            mergedHoldsTip: lookup.pullRequest?.state == .merged && lookup.problems.isEmpty
        ))
    }

    static func localProblems(_ worktree: Worktree) -> [String] {
        var problems: [String] = []
        if worktree.branch == nil {
            problems.append("HEAD is detached: there is no branch to match with a pull request.")
        } else if worktree.tip == nil {
            problems.append("The branch has no commits.")
        }
        if !worktree.changes.isEmpty {
            problems.append("Uncommitted changes: \(summarized(worktree.changes)).")
        }
        if !worktree.hiddenFiles.isEmpty {
            problems.append(
                "Files git status doesn't check (skip-worktree or assume-unchanged): \(summarized(worktree.hiddenFiles))."
            )
        }
        if !worktree.nestedWorktrees.isEmpty {
            problems.append("Other worktrees are inside it: \(summarized(worktree.nestedWorktrees)).")
        }
        if worktree.isLocked {
            problems.append("The worktree is locked (git worktree unlock).")
        }
        return problems
    }

    enum WorktreeRead: Equatable {
        case folderMissing
        case unavailable(String)
        case worktree(Worktree)
    }

    static func readWorktree(at path: String, agentFolders: [String] = [], tools: Tools) -> WorktreeRead {
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        else { return .folderMissing }
        guard isDirectory.boolValue, let resolved = path.realPath else {
            return .unavailable("\(path) is not a folder.")
        }
        let location: Location
        switch locate(resolved, tools: tools) {
        case .success(let found): location = found
        case .failure(let failure): return .unavailable(failure.message)
        }

        let head = git(["symbolic-ref", "-q", "HEAD"], in: resolved, tools: tools)
        let headRef = head.stdout.trimmingCharacters(in: .newlines)
        let branch: String?
        if head.status == 0, headRef.hasPrefix("refs/heads/") {
            branch = String(headRef.dropFirst("refs/heads/".count))
        } else if head.status == 1 {
            branch = nil
        } else {
            return .unavailable(head.stderr.firstLine ?? "git couldn't read HEAD in \(path).")
        }
        let tipRead = git(["rev-parse", "-q", "--verify", "HEAD"], in: resolved, tools: tools)
        let tip = tipRead.status == 0 ? tipRead.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""

        let startFolders = Set(agentFolders.compactMap { folder -> String? in
            guard let real = folder.realPath, real.hasPrefix(resolved + "/") else { return nil }
            return String(real.dropFirst(resolved.count + 1))
        })
        let files: FileState
        switch readFiles(at: resolved, startFolders: startFolders, tools: tools) {
        case .success(let read): files = read
        case .failure(let failure): return .unavailable(failure.message)
        }
        return .worktree(Worktree(
            path: resolved,
            mainCheckout: location.mainCheckout,
            commonDirectory: location.commonDirectory,
            branch: branch,
            tip: tip.isEmpty ? nil : tip,
            isLocked: location.isLocked,
            changes: files.changes,
            hiddenFiles: files.hiddenFiles,
            nestedWorktrees: location.nestedWorktrees,
            untrackedDisposable: files.untrackedDisposable,
            modifiedDisposable: files.modifiedDisposable,
            deletedDisposable: files.deletedDisposable,
            ignoredEntries: files.ignoredEntries,
            buildOutput: files.buildOutput,
            startFolders: startFolders.sorted()
        ))
    }

    struct ReadFailure: Error {
        let message: String
    }

    private struct Location {
        let mainCheckout: String
        let commonDirectory: String
        let isLocked: Bool
        let nestedWorktrees: [String]
    }

    /// Where the worktree sits in its repository, from git's own listing:
    /// the checkout git runs in to remove it, and worktrees nested inside.
    private static func locate(_ resolved: String, tools: Tools) -> Result<Location, ReadFailure> {
        let paths = git(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"],
            in: resolved, tools: tools
        )
        guard paths.status == 0 else {
            if isDanglingWorktreeLink(resolved) {
                return .failure(ReadFailure(message:
                    "git no longer tracks \(resolved): its worktree entry is gone. Delete the folder yourself."))
            }
            return .failure(ReadFailure(message: paths.stderr.firstLine ?? "\(resolved) is not in a git repository."))
        }
        let lines = paths.stdout.split(separator: "\n").map(String.init)
        guard lines.count == 3, lines[0].realPath == resolved else {
            return .failure(ReadFailure(message: "\(resolved) is not the top level of a git checkout."))
        }
        guard let gitDir = lines[1].realPath, let commonDir = lines[2].realPath else {
            return .failure(ReadFailure(message: "git couldn't locate the repository of \(resolved)."))
        }
        guard gitDir != commonDir else {
            return .failure(ReadFailure(message: "\(resolved) is a repository's main checkout, not a linked worktree."))
        }
        guard (gitDir as NSString).deletingLastPathComponent == commonDir + "/worktrees" else {
            return .failure(ReadFailure(message: "\(resolved) is not a linked worktree."))
        }
        // git lists the main checkout (or the bare repository) first. The
        // listing must also hold this very folder: a crafted `.git` file can
        // point any folder at another repository's worktree entry.
        guard let listing = worktreeListing(in: resolved, tools: tools),
              let main = listing.first?.path.realPath,
              main != resolved,
              let entry = listing.first(where: { $0.path.realPath == resolved })
        else {
            return .failure(ReadFailure(message: "git doesn't list \(resolved) as a worktree of its repository."))
        }
        let mainDirs = git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: main, tools: tools)
        guard mainDirs.status == 0,
              mainDirs.stdout.trimmingCharacters(in: .newlines).realPath == commonDir
        else {
            return .failure(ReadFailure(message: "The main checkout of \(resolved), \(main), can't be used."))
        }
        let nested = listing.compactMap { other -> String? in
            guard let otherPath = other.path.realPath, otherPath.hasPrefix(resolved + "/") else { return nil }
            return String(otherPath.dropFirst(resolved.count + 1))
        }
        return .success(Location(
            mainCheckout: main, commonDirectory: commonDir, isLocked: entry.isLocked, nestedWorktrees: nested.sorted()
        ))
    }

    /// A `.git` file whose `gitdir:` points at a folder that's gone: what
    /// a `git worktree remove` that failed midway leaves behind.
    private static func isDanglingWorktreeLink(_ path: String) -> Bool {
        guard let contents = try? String(contentsOfFile: path + "/.git", encoding: .utf8),
              contents.hasPrefix("gitdir: ")
        else { return false }
        let target = contents.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
        let absolute = target.hasPrefix("/") ? target : path + "/" + target
        return !FileManager.default.fileExists(atPath: absolute)
    }

    private struct FileState {
        var changes: [String] = []
        var hiddenFiles: [String] = []
        var untrackedDisposable: [String] = []
        var modifiedDisposable: [String] = []
        var deletedDisposable: [String] = []
        var ignoredEntries: [String] = []
        var buildOutput: [String] = []
    }

    /// What `git worktree remove` would find in the folder: changes and
    /// untracked files (which make it refuse), ignored ones (which it
    /// deletes), and edits hidden from both.
    private static func readFiles(
        at path: String, startFolders: Set<String>, tools: Tools
    ) -> Result<FileState, ReadFailure> {
        let status = git(
            ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"],
            in: path, tools: tools
        )
        let ignored = git(
            ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory", "--no-empty-directory"],
            in: path, tools: tools
        )
        let flagged = git(["ls-files", "-z", "-v"], in: path, tools: tools)
        for result in [status, ignored, flagged] where result.status != 0 {
            return .failure(ReadFailure(message: result.stderr.firstLine ?? "git couldn't list the files of \(path)."))
        }
        var files = FileState()
        for entry in statusEntries(status.stdout) {
            guard isDisposable(entry, startFolders: startFolders) else {
                files.changes.append(describe(entry))
                continue
            }
            switch entry.code {
            case "??": files.untrackedDisposable.append(entry.path)
            case " M", " T": files.modifiedDisposable.append(entry.path)
            default: files.deletedDisposable.append(entry.path)
            }
        }
        files.untrackedDisposable.sort()
        files.modifiedDisposable.sort()
        files.deletedDisposable.sort()
        var ignoredEntries = ignored.stdout.split(separator: "\0").map(String.init)
        var shown: [String] = []
        // git doesn't look into an untracked folder holding a file it shows
        // (local settings, a handover), and lists it as one entry once that
        // file is gone: below the topmost untracked folder that may hold
        // one, ignored files are listed as their patterns match them.
        let roots = Set(([".claude"] + startFolders.flatMap { [$0, $0 + "/.claude"] }).compactMap { folder in
            untrackedRoot(of: folder, in: path, tools: tools)
        }).sorted()
        if !roots.isEmpty {
            let matching = git(
                ["--literal-pathspecs", "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching", "--"]
                    + roots.map { $0 + "/" },
                in: path, tools: tools
            )
            guard matching.status == 0 else {
                return .failure(ReadFailure(message: matching.stderr.firstLine ?? "git couldn't list the files of \(path)."))
            }
            let isInside = { (entry: String) in roots.contains { entry.hasPrefix($0 + "/") } }
            let listed = statusEntries(matching.stdout).filter { isInside($0.path) }
            ignoredEntries = ignoredEntries.filter { !isInside($0) } + listed.filter { $0.code == "!!" }.map(\.path)
            shown = listed.filter { $0.code == "??" }.map(\.path)
        }
        let named = ignoredEntries.filter(isRegenerable)
        if !named.isEmpty {
            // Exit 1: none of them is ignored by a pattern of its own. On
            // standard input: there may be more than a command line takes.
            let matched = git(
                ["check-ignore", "--stdin", "-z"], in: path, tools: tools, input: Data(named.map { $0 + "\0" }.joined().utf8)
            )
            guard [0, 1].contains(matched.status) else {
                return .failure(ReadFailure(message: matched.stderr.firstLine ?? "git check-ignore failed in \(path)."))
            }
            let patterned = Set(matched.stdout.split(separator: "\0").map(String.init))
            files.buildOutput = named.filter { patterned.contains($0) }.sorted()
        }
        files.ignoredEntries = folded(ignoredEntries, below: roots, keeping: shown + files.buildOutput).sorted()
        files.hiddenFiles = hiddenEntries(flagged.stdout).filter { relative in
            var info = stat()
            return lstat(path + "/" + relative, &info) == 0
        }
        return .success(files)
    }

    /// `entries` below `roots` grouped as `git ls-files --directory` would:
    /// each into the topmost folder that holds none of `kept` (files git
    /// shows, build output). The other entries as they are.
    static func folded(_ entries: [String], below roots: [String], keeping kept: [String]) -> [String] {
        Array(Set(entries.map { entry -> String in
            guard !kept.contains(entry), let root = roots.first(where: { entry.hasPrefix($0 + "/") }) else { return entry }
            var folders = [root]
            for component in entry.dropFirst(root.count + 1).split(separator: "/").dropLast() {
                folders.append(folders[folders.count - 1] + "/" + component)
            }
            let top = folders.first { folder in !kept.contains { $0.hasPrefix(folder + "/") } }
            return top.map { $0 + "/" } ?? entry
        }))
    }

    /// The topmost folder on the way to `folder`, relative to `worktree`,
    /// that HEAD doesn't hold; nil when HEAD holds them all, or one of them
    /// isn't a folder.
    private static func untrackedRoot(of folder: String, in worktree: String, tools: Tools) -> String? {
        let components = folder.split(separator: "/")
        for end in components.indices {
            let prefix = components[...end].joined(separator: "/")
            let type = (try? FileManager.default.attributesOfItem(atPath: worktree + "/" + prefix))?[.type] as? FileAttributeType
            guard type == .typeDirectory else { return nil }
            if git(["cat-file", "-e", "HEAD:" + prefix], in: worktree, tools: tools).status != 0 { return prefix }
        }
        return nil
    }

    struct StatusEntry: Equatable {
        /// The two-letter XY code, e.g. " M", "??", "R ".
        let code: String
        let path: String
    }

    /// "Sources/a.swift (modified)", "b.swift (staged, then deleted)": a
    /// `git status` entry in words, the index's change first.
    static func describe(_ entry: StatusEntry) -> String {
        let code = Array(entry.code)
        guard entry.code != "??" else { return "\(entry.path) (untracked)" }
        guard code.count == 2 else { return "\(entry.path) (unreadable git status)" }
        guard !BranchReview.isUnmerged(entry.code) else { return "\(entry.path) (in conflict)" }
        let staged: [Character: String] = [
            "A": "added, staged", "D": "deleted, staged", "R": "renamed, staged", "C": "copied, staged"
        ]
        // " A": added with --intent-to-add.
        let unstaged: [Character: String] = ["A": "to be added", "D": "deleted"]
        let states = [
            code[0] == " " ? nil : staged[code[0]] ?? "staged",
            code[1] == " " ? nil : unstaged[code[1]] ?? "modified"
        ].compactMap { $0 }
        return "\(entry.path) (\(states.joined(separator: ", then ")))"
    }

    /// Parses `git status --porcelain=v1 -z`. A rename or copy entry is
    /// followed by its original path, which is skipped.
    static func statusEntries(_ output: String) -> [StatusEntry] {
        statusEntries(Data(output.utf8))
    }

    /// The same, cut by bytes and decoded leniently: a path starting with a
    /// combining accent would make one Character of it and the space before.
    static func statusEntries(_ data: Data) -> [StatusEntry] {
        var entries: [StatusEntry] = []
        scanStatus(data) { entries.append($0); return true }
        return entries
    }

    /// Hands `visit` each entry of `git status --porcelain=v1 -z` output,
    /// cut by bytes, until it returns false.
    static func scanStatus(_ data: Data, _ visit: (StatusEntry) -> Bool) {
        var start = data.startIndex
        var skipsNext = false
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0) ?? data.endIndex
            let field = data[start..<end]
            start = end < data.endIndex ? data.index(after: end) : end
            guard !field.isEmpty else { continue }
            // A rename's or a copy's original path.
            if skipsNext {
                skipsNext = false
                continue
            }
            // Malformed: a change no one can read, never a clean tree.
            guard field.count > 3 else {
                guard visit(StatusEntry(code: "", path: String(decoding: field, as: UTF8.self))) else { return }
                continue
            }
            let code = String(decoding: field.prefix(2), as: UTF8.self)
            skipsNext = code.contains("R") || code.contains("C")
            guard visit(StatusEntry(code: code, path: String(decoding: field.dropFirst(3), as: UTF8.self))) else { return }
        }
    }

    /// Paths `git ls-files -v -z` tags skip-worktree ("S") or
    /// assume-unchanged (a lowercase tag).
    /// Cut by bytes, like `statusEntries`.
    static func hiddenEntries(_ output: String) -> [String] {
        Data(output.utf8).split(separator: 0).compactMap { field in
            guard field.count > 2, let tag = field.first,
                  (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(tag) || tag == UInt8(ascii: "S")
            else { return nil }
            return String(decoding: field.dropFirst(2), as: UTF8.self)
        }
    }

    struct ListedWorktree: Equatable, Sendable {
        var path: String
        var isLocked = false
        /// The checked-out commit. Nil for a bare repository, or a branch
        /// without commits.
        var head: String?
        /// Without `refs/heads/`. Nil on a detached HEAD or in a bare
        /// repository.
        var branch: String?
        /// The bare repository itself, listed first: it has no files.
        var isBare = false
        /// Its folder is gone: `git worktree prune` would drop the entry.
        var isPrunable = false
    }

    /// `git worktree list --porcelain -z`, run in `directory`. The first
    /// entry is the main working tree, or the bare repository.
    static func worktreeListing(in directory: String, tools: Tools) -> [ListedWorktree]? {
        let result = git(["worktree", "list", "--porcelain", "-z"], in: directory, tools: tools)
        guard result.status == 0 else { return nil }
        return parseWorktreeListing(result.stdout)
    }

    static func parseWorktreeListing(_ output: String) -> [ListedWorktree] {
        var listed: [ListedWorktree] = []
        var current: ListedWorktree?
        // Attributes end with NUL; an empty field ends an entry.
        for field in output.split(separator: "\0", omittingEmptySubsequences: false) {
            if field.hasPrefix("worktree ") {
                current = ListedWorktree(path: String(field.dropFirst("worktree ".count)))
            } else if field.hasPrefix("HEAD ") {
                // An unborn branch reads as all zeros.
                let head = field.dropFirst("HEAD ".count)
                current?.head = head.allSatisfy { $0 == "0" } ? nil : String(head)
            } else if field.hasPrefix("branch ") {
                let ref = field.dropFirst("branch ".count)
                current?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : String(ref)
            } else if field == "bare" {
                current?.isBare = true
            } else if field == "locked" || field.hasPrefix("locked ") {
                current?.isLocked = true
            } else if field == "prunable" || field.hasPrefix("prunable ") {
                current?.isPrunable = true
            } else if field.isEmpty, let entry = current {
                listed.append(entry)
                current = nil
            }
        }
        return listed
    }

    // MARK: - Helpers

    /// "a, b, c and 4 more".
    static func summarized(_ items: [String], limit: Int = 3) -> String {
        guard items.count > limit else { return items.joined(separator: ", ") }
        return items.prefix(limit).joined(separator: ", ") + " and \(items.count - limit) more"
    }

    static func short(_ objectID: String) -> String { String(objectID.prefix(7)) }

    static func output(of result: GitResult) -> String {
        let text = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return text.isEmpty ? "exit status \(result.status)" : text
    }

    static func git(
        _ arguments: [String], in directory: String, tools: Tools, timeout: TimeInterval? = nil, input: Data? = nil,
        environment: BoundedProcess.Environment? = nil
    ) -> GitResult {
        run(executable: tools.gitPath, arguments: arguments, in: directory, tools: tools, timeout: timeout, input: input,
            environment: environment)
    }

    /// Reads never take optional locks (`git status` would rewrite the
    /// index); writes take the locks they need regardless. Output that
    /// isn't UTF-8 fails the run rather than reading as empty. The child
    /// gets Nirux's environment with the tools' over it, or `environment`.
    static func run(
        executable: String, arguments: [String], in directory: String, tools: Tools, timeout: TimeInterval? = nil,
        input: Data? = nil, environment: BoundedProcess.Environment? = nil
    ) -> GitResult {
        let name = (executable as NSString).lastPathComponent
        guard let result = BoundedProcess.execute(
            executableURL: URL(fileURLWithPath: executable),
            arguments: arguments,
            currentDirectoryURL: URL(fileURLWithPath: directory),
            environment: environment ?? .inherited(adding: tools.runEnvironment),
            standardInput: input,
            timeout: timeout ?? tools.timeout,
            captureStandardError: true
        ), result.stop == nil, let status = result.terminationStatus else {
            return GitResult(status: -1, stdout: "", stderr: "\(name) could not start or timed out")
        }
        let stderr = String(data: result.standardError, encoding: .utf8) ?? ""
        guard let stdout = String(data: result.standardOutput, encoding: .utf8) else {
            return GitResult(status: -1, stdout: "", stderr: "\(name) printed output that isn't UTF-8\n\(stderr)")
        }
        return GitResult(status: status, stdout: stdout, stderr: stderr)
    }
}
