import CryptoKit
import Foundation

/// A task's code as it goes to Nirux Cloud and comes back. A repository
/// task's snapshot is one commit on top of HEAD, made through a temporary
/// index, so the branch, the index and the files stay as they are; it holds
/// what `git add -A` stages: tracked files and untracked ones git doesn't
/// ignore (.env, build output, credentials stay on the Mac). It travels as a
/// folder with a `.git` made for the trip (`repositoryArchive`), or, chosen
/// apart, pushed to origin. A folder task travels as a tar.gz of its folder.
enum CloudSnapshot {
    /// What the code was when it went online, to tell whether it changed
    /// here since.
    struct Taken: Codable, Equatable, Sendable {
        /// The snapshot commit, on the hidden branch; nil for a folder.
        var commit: String?
        /// HEAD then, the snapshot's parent; nil for a folder.
        var head: String?
        /// The worktree's tree, or the folder's digest (`digest(of:)`).
        var content: String
        var localBranch: String?
        var folderFiles: [String: String]?
    }

    struct Failure: LocalizedError, Equatable {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    /// An archive past what the server takes, in bytes: the archive's, and
    /// the most the server takes in base64.
    struct Oversize: LocalizedError, Equatable {
        let archive: Int
        let limit: Int

        /// "its archive comes to 30 MB, and Nirux Cloud takes at most 25 MB".
        var sizes: String {
            "its archive comes to \(size(archive)), and Nirux Cloud takes at most \(size(limit / 4 * 3))"
        }

        var errorDescription: String? { "Too large to send: \(sizes)." }
    }

    /// "25 MB"
    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    static func base64Length(_ bytes: Int) -> Int {
        (bytes + 2) / 3 * 4
    }

    /// Past this, Cloudflare refuses the request (100 MB on its Free and
    /// Pro plans), the archive and the conversation together.
    static let maxUploadBytes = 90_000_000

    /// `nirux/online/<title>-<id>`, under the 255 bytes git takes.
    static func branch(title: String, taskID: String, under folder: String = "nirux/online/") -> String {
        let words = title.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        return folder + String(words.prefix(48)) + (words.isEmpty ? "" : "-") + taskID.lowercased().prefix(8)
    }

    // MARK: - Repository

    /// origin as an https URL the server can clone, without credentials.
    static func originURL(in cwd: String) throws -> String {
        // As configured: an insteadOf rewrite is this Mac's own.
        guard let remote = try? git(["config", "--get", "remote.origin.url"], in: cwd), !remote.isEmpty else {
            throw Failure("This repository has no origin remote, so the server couldn’t clone it.")
        }
        return try cloneURL(of: remote)
    }

    static func cloneURL(of remote: String) throws -> String {
        if let repository = GitHubRepository.gitHubOwnerAndName(remoteURL: remote) {
            return "https://github.com/\(repository).git"
        }
        guard var parts = URLComponents(string: remote), parts.scheme == "https" else {
            throw Failure("origin isn’t an https or GitHub remote, so the server couldn’t clone it.")
        }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? remote
    }

    /// Where the server's page says the code of the task in `cwd` is:
    /// origin (`originURL`) on the branch checked out, or a folder, on a
    /// detached HEAD too.
    static func workspace(in cwd: String) -> NiruxCloud.Workspace {
        guard let branch = try? git(["symbolic-ref", "--short", "-q", "HEAD"], in: cwd), !branch.isEmpty,
              let origin = try? originURL(in: cwd)
        else { return .folder }
        return .repository(url: origin, branch: branch)
    }

    static func withIndex<T>(in cwd: String, seededFrom tree: String, _ body: ([String: String]) throws -> T) throws -> T {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try git(["read-tree", tree], in: cwd, environment: environment)
        return try body(environment)
    }

    /// `workTree`: other files than the checkout's, read with this
    /// repository's config, its fsmonitor left out (it watches the checkout).
    private static func withWorktreeIndex<T>(
        in cwd: String, seededFrom tree: String, workTree: String? = nil, _ body: ([String: String]) throws -> T
    ) throws -> T {
        try withIndex(in: cwd, seededFrom: tree) { index in
            let elsewhere = workTree.map {
                ["GIT_WORK_TREE": $0, "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.fsmonitor", "GIT_CONFIG_VALUE_0": "false"]
            }
            let environment = index.merging(elsewhere ?? [:]) { $1 }
            try git(["add", "--all"], in: cwd, environment: environment)
            return try body(environment)
        }
    }

    static func tree(in cwd: String, seededFrom tree: String = "HEAD", workTree: String? = nil) throws -> String {
        try withWorktreeIndex(in: cwd, seededFrom: tree, workTree: workTree) { try git(["write-tree"], in: cwd, environment: $0) }
    }

    /// The snapshot commit, its parent HEAD.
    static func take(in cwd: String) throws -> Taken {
        let head = try git(["rev-parse", "HEAD"], in: cwd)
        let localBranch = try git(["symbolic-ref", "HEAD"], in: cwd)
        try requireUnstaged(in: cwd)
        let tree = try tree(in: cwd)
        let commit = try git(
            ["commit-tree", tree, "-p", head, "-m", "Nirux Cloud: the work in progress as the task went online"],
            in: cwd, environment: identity
        )
        return Taken(commit: commit, head: head, content: tree, localBranch: localBranch)
    }

    /// Create only: a branch left by another handoff still belongs to it.
    static func push(_ commit: String, to branch: String, in cwd: String) throws {
        try git(["push", "--quiet", "--force-with-lease=refs/heads/\(branch):", "origin", "\(commit):refs/heads/\(branch)"], in: cwd, timeout: 600)
    }

    // MARK: - Repository, through the server

    /// How much history a repository task takes along, the first that fits:
    /// all of it (nil), its newest 100 commits, HEAD alone.
    static let historyDepths: [Int?] = [nil, 100, 1]

    /// A repository task's code as the folder the server unpacks, in a
    /// tar.gz: the files of `taken`, and a `.git` made for the trip, not
    /// this checkout's (no local config, credentials, hooks, alternates or
    /// other refs): HEAD's branch with as much history as fits `limit` in
    /// base64, the work in progress uncommitted on top. Origin goes along
    /// when the server could clone it, and so does who commits here.
    static func repositoryArchive(
        _ taken: Taken, in cwd: String, limit: Int = NiruxCloud.maxArchiveLength
    ) throws -> (archive: Data, depth: Int?) {
        guard let head = taken.head, let branch = taken.localBranch else { throw Failure("This task went online as a folder.") }
        let repository = try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: cwd)
        let stored = try storedBytes(in: cwd)
        var smallest = Int.max
        for depth in historyDepths where depth != nil || base64Length(stored) <= limit {
            let archive = try withScratchFolder { stage in
                try makePortable(stage, head: head, branch: branch, content: taken.content, depth: depth, from: repository, in: cwd)
                return try run("/usr/bin/tar", ["-czf", "-", "--no-mac-metadata", "-C", stage.path, "."], in: stage.path)
            }
            if base64Length(archive.count) <= limit { return (archive, depth) }
            smallest = min(smallest, archive.count)
        }
        throw Oversize(archive: smallest, limit: limit)
    }

    /// `stage` becomes the task's folder as it travels: a repository whose
    /// only branch is HEAD's, `depth` commits deep, its index HEAD's and its
    /// files `content`'s. This checkout is read through upload-pack and its
    /// objects only.
    private static func makePortable(
        _ stage: URL, head: String, branch: String, content: String, depth: Int?, from repository: String, in cwd: String
    ) throws {
        let name = branch.hasPrefix("refs/heads/") ? String(branch.dropFirst("refs/heads/".count)) : branch
        try git(["init", "--quiet", "--template=", "--initial-branch=" + name, stage.path], in: cwd)
        let config = stage.appendingPathComponent(".git/config")
        try Data().write(to: config)
        for (key, value) in portableConfig(in: cwd) { try git(["config", "--file", config.path, key, value], in: cwd) }
        try git(["fetch", "--quiet", "--no-tags"] + (depth.map { ["--depth=\($0)"] } ?? []) + [repository, head], in: stage.path, timeout: 600)
        try git(["update-ref", branch, head], in: stage.path)
        try withIndex(in: cwd, seededFrom: content) { index in
            try git(["checkout-index", "--all"], in: cwd, environment: index.merging(["GIT_WORK_TREE": stage.path]) { $1 })
        }
        try git(["read-tree", head], in: stage.path)
        // They name this Mac's path to the repository.
        for local in ["FETCH_HEAD", "logs"] { try? FileManager.default.removeItem(at: stage.appendingPathComponent(".git/" + local)) }
    }

    /// The trip's config: none of this checkout's but origin, when the server
    /// could clone it (`originURL`: no credentials), and who commits here,
    /// so that commits made online are the user's.
    private static func portableConfig(in cwd: String) -> [(String, String)] {
        var config = [("core.repositoryformatversion", "0"), ("core.filemode", "true"), ("core.bare", "false"), ("core.logallrefupdates", "true")]
        for key in ["user.name", "user.email"] {
            if let value = try? git(["config", key], in: cwd), !value.isEmpty { config.append((key, value)) }
        }
        if let origin = try? originURL(in: cwd) {
            config += [("remote.origin.url", origin), ("remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")]
        }
        return config
    }

    /// What this repository's objects take on disk, packed and loose.
    private static func storedBytes(in cwd: String) throws -> Int {
        try git(["count-objects", "-v"], in: cwd).split(separator: "\n").reduce(0) { total, line in
            let parts = line.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, ["size", "size-pack"].contains(parts[0]), let kibibytes = Int(parts[1]) else { return total }
            return total + kibibytes * 1024
        }
    }

    /// The snapshot sent, and so its files, kept here until the task is
    /// back: nothing else refers to them.
    static func sentRef(_ sessionID: String) -> String { "refs/nirux/cloud/sent/" + sessionID }

    /// The HEAD the server sent back.
    static func returnedRef(_ sessionID: String) -> String { "refs/nirux/cloud/returned/" + sessionID }

    static func keep(_ taken: Taken, sessionID: String, in cwd: String) throws {
        guard let commit = taken.commit else { throw Failure("This task went online as a folder.") }
        try git(["update-ref", sentRef(sessionID), commit], in: cwd)
    }

    /// Once the task is back: the snapshot goes, and so does the online
    /// HEAD the branch holds; one it doesn't (history rewritten online) stays.
    static func release(sessionID: String, in cwd: String) {
        _ = try? git(["update-ref", "-d", sentRef(sessionID)], in: cwd)
        let returned = returnedRef(sessionID)
        if (try? git(["merge-base", "--is-ancestor", returned, "HEAD"], in: cwd)) != nil {
            _ = try? git(["update-ref", "-d", returned], in: cwd)
        }
    }

    /// What came back for a repository task in `folder`, as the server sent
    /// it: the HEAD to install, its commits copied into this repository
    /// (`returnedRef` holds them), and the tree of the folder's files as git
    /// here reads them. The folder's `.git` serves only as objects to copy
    /// and a HEAD to read: none of its config, hooks, alternates or refs
    /// reaches git, and its objects pass git's checks. A HEAD that doesn't
    /// descend from the one sent (history rewritten online) leaves the branch
    /// where it was: the files come back all the same.
    static func returnedRepository(_ folder: URL, taken: Taken, sessionID: String, in cwd: String) throws -> (head: String, tree: String) {
        guard let head = taken.head else { throw Failure("This task went online as a folder.") }
        let objects = try portableObjects(in: folder)
        let online = try returnedHead(folder.appendingPathComponent(".git"))
        let alternates = ["GIT_ALTERNATE_OBJECT_DIRECTORIES": objects.path]
        guard (try? git(["cat-file", "-e", online + "^{commit}"], in: cwd, environment: alternates)) != nil else {
            throw Failure("The returned repository’s HEAD names no commit.")
        }
        let listed = try run("/usr/bin/git", ["rev-list", "--objects", online, "--not", head], in: cwd, environment: alternates)
        if !listed.isEmpty {
            let pack = try run("/usr/bin/git", ["pack-objects", "--quiet", "--stdout"], in: cwd, environment: alternates, input: listed)
            try run("/usr/bin/git", ["index-pack", "--stdin", "--strict"], in: cwd, input: pack)
        }
        try git(["update-ref", returnedRef(sessionID), online], in: cwd)
        let installed = installable(online, over: head, in: cwd)
        // A file that went and is still there comes back, even if a .gitignore written online leaves it out.
        let kept = try entries(in: taken.content, cwd: cwd).keys.filter { (try? fingerprintIfPresent(folder.appendingPathComponent($0))) != nil }
        let tree = try withWorktreeIndex(in: cwd, seededFrom: installed, workTree: folder.path) { index in
            if !kept.isEmpty {
                try run("/usr/bin/git", ["add", "--force", "--pathspec-from-file=-", "--pathspec-file-nul"], in: cwd,
                        environment: index.merging(["GIT_LITERAL_PATHSPECS": "1"]) { $1 }, input: Data(kept.joined(separator: "\0").utf8))
            }
            return try git(["write-tree"], in: cwd, environment: index)
        }
        return (installed, tree)
    }

    /// `online`, unless its history was rewritten: the branch then stays at `head`.
    static func installable(_ online: String, over head: String, in cwd: String) -> String {
        (try? git(["merge-base", "--is-ancestor", head, online], in: cwd)) != nil ? online : head
    }

    /// The returned folder's objects, once its `.git` is plainly a folder of
    /// them: no link, and no other store they point to.
    private static func portableObjects(in folder: URL) throws -> URL {
        let objects = folder.appendingPathComponent(".git/objects")
        guard isDirectory(folder.appendingPathComponent(".git")), isDirectory(objects) else {
            throw Failure("The server sent the task’s folder without its repository.")
        }
        let linked = (FileManager.default.enumerator(at: objects, includingPropertiesForKeys: [.isSymbolicLinkKey])?.allObjects ?? [])
            .contains { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink } != false }
        guard !linked else { throw Failure("The returned repository links to files outside it.") }
        for pointer in ["info/alternates", "info/http-alternates"] {
            try? FileManager.default.removeItem(at: objects.appendingPathComponent(pointer))
        }
        return objects
    }

    /// The commit the returned `.git`'s HEAD names, read from its files.
    private static func returnedHead(_ gitDir: URL) throws -> String {
        let unreadable = Failure("Nirux couldn’t read the returned repository’s HEAD.")
        // A regular file only: a link could lead anywhere, a FIFO would never end.
        func read(_ path: String) -> String? {
            let url = gitDir.appendingPathComponent(path)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size < 1_000_000 else { return nil }
            return (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard var value = read("HEAD") else { throw unreadable }
        if value.hasPrefix("ref: ") {
            let ref = String(value.dropFirst("ref: ".count))
            guard ref.hasPrefix("refs/heads/"), !ref.split(separator: "/").contains("..") else { throw unreadable }
            let lines: [Substring] = read("packed-refs")?.split(separator: "\n") ?? []
            let packed: Substring? = lines.first { $0.hasSuffix(" " + ref) }?.split(separator: " ").first
            guard let found = read(ref) ?? packed.map(String.init) else { throw unreadable }
            value = found
        }
        guard isObjectID(value) else { throw unreadable }
        return value.lowercased()
    }

    static func isObjectID(_ value: String) -> Bool { [40, 64].contains(value.count) && value.allSatisfy(\.isHexDigit) }

    static func withScratchFolder<T>(_ body: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try body(folder)
    }

    static func deleteBranch(_ branch: String, at commit: String, in cwd: String) throws {
        let ref = "refs/heads/" + branch
        if try git(["ls-remote", "--refs", "origin", ref], in: cwd).isEmpty { return }
        try git(["push", "--quiet", "--force-with-lease=\(ref):\(commit)", "origin", ":\(ref)"], in: cwd, timeout: 120)
    }

    private static func requireUnstaged(in cwd: String) throws {
        guard (try? git(["diff", "--cached", "--quiet", "HEAD", "--"], in: cwd)) != nil else {
            throw Failure("Commit or unstage the staged changes in this checkout first.")
        }
    }

    /// Whether the code here is still what went online.
    static func isUnchanged(since taken: Taken, in cwd: String) throws -> Bool {
        guard let head = taken.head else {
            let folder = URL(fileURLWithPath: cwd)
            if let before = taken.folderFiles { return try fingerprints(in: folder) == before }
            return try digest(of: folder) == taken.content
        }
        guard let localBranch = taken.localBranch, try git(["symbolic-ref", "HEAD"], in: cwd) == localBranch,
              (try? requireUnstaged(in: cwd)) != nil else { return false }
        return try git(["rev-parse", "HEAD"], in: cwd) == head && tree(in: cwd) == taken.content
    }

    static func returnTip(_ branch: String, taken: Taken, in cwd: String) throws -> String {
        guard let commit = taken.commit else { throw Failure("This task went online as a folder.") }
        try git(["fetch", "--quiet", "origin", "refs/heads/\(branch)"], in: cwd, timeout: 600)
        let tip = try git(["rev-parse", "FETCH_HEAD"], in: cwd)
        try git(["merge-base", "--is-ancestor", commit, tip], in: cwd)
        return tip
    }

    static func bringBack(_ branch: String, taken: Taken, in cwd: String) throws {
        try applyTip(returnTip(branch, taken: taken, in: cwd), taken: taken, in: cwd, retry: false)
    }

    static func applyTip(_ tip: String, taken: Taken, in cwd: String, retry: Bool) throws {
        try applyReturn(head: tip, tree: git(["rev-parse", "\(tip)^{tree}"], in: cwd), taken: taken, in: cwd, retry: retry)
    }

    /// Puts the branch at `returnedHead` (a descendant of the HEAD sent, or
    /// that HEAD), the index at its tree and the files at `target`: what
    /// `returnedHead` doesn't hold stays uncommitted, as it was online.
    static func applyReturn(head returnedHead: String, tree target: String, taken: Taken, in cwd: String, retry: Bool) throws {
        guard let localBranch = taken.localBranch, try git(["symbolic-ref", "HEAD"], in: cwd) == localBranch else { throw changedHere }
        let head = try git(["rev-parse", "HEAD"], in: cwd)
        guard head == taken.head || (retry && head == returnedHead) else { throw changedHere }
        let returned = try entries(in: target, cwd: cwd)
        // read-tree and update-ref commit separately. Only their recorded two index states are replayable.
        let indexInstalled = retry && (try? git(["diff", "--cached", "--quiet", returnedHead, "--"], in: cwd)) != nil
        if !indexInstalled { try requireUnstaged(in: cwd) }
        let before = try entries(in: taken.content, cwd: cwd)
        if retry {
            try validatePartial(try entries(in: tree(in: cwd, seededFrom: taken.content), cwd: cwd), before: before, after: returned)
        }
        let ignored = try run("/usr/bin/git", ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"], in: cwd)
        // A returned file lands on an ignored one here only where it went from here, or where it is
        // already those very bytes (installed by an earlier try).
        for path in String(decoding: ignored, as: UTF8.self).split(separator: "\0").map(String.init) {
            let parts = path.split(separator: "/")
            let landsOn = (1...parts.count).contains { returned[parts.prefix($0).joined(separator: "/")] != nil && before[parts.prefix($0).joined(separator: "/")] == nil }
                || returned.keys.contains { $0.hasPrefix(path + "/") && before[$0] == nil }
            guard landsOn else { continue }
            guard let entry = returned[path], entry.hasPrefix("100"), try git(["hash-object", "--", path], in: cwd) == entry.split(separator: " ").last.map(String.init)
            else { throw Failure("git ignores \(path) here, and the session brings its own. Move it elsewhere, then try Resume Here again.") }
        }
        // Files that were untracked here belonged to the snapshot too. Its index lets checkout remove them.
        try withWorktreeIndex(in: cwd, seededFrom: taken.content) { index in
            let current = try git(["write-tree"], in: cwd, environment: index)
            if current != taken.content {
                guard retry else { throw changedHere }
                try validatePartial(try entries(in: current, cwd: cwd), before: before, after: returned)
            }
            try git(["read-tree", "--reset", "-u", target], in: cwd, environment: index)
        }
        // Seeded from the trees compared: a file they hold counts even where a .gitignore leaves it out.
        guard try tree(in: cwd, seededFrom: target) == target,
              try git(["symbolic-ref", "HEAD"], in: cwd) == localBranch else { throw changedHere }
        try git(["read-tree", returnedHead], in: cwd)
        try git(["update-ref", localBranch, returnedHead, head], in: cwd)
        guard try isInstalled(returnedHead, tree: target, branch: localBranch, in: cwd) else { throw changedHere }
    }

    private static func isInstalled(_ tip: String, tree target: String, branch: String, in cwd: String) throws -> Bool {
        try git(["symbolic-ref", "HEAD"], in: cwd) == branch && git(["rev-parse", "HEAD"], in: cwd) == tip
            && git(["diff", "--cached", "--quiet", tip, "--"], in: cwd).isEmpty && tree(in: cwd, seededFrom: target) == target
    }

    static func entries(in tree: String, cwd: String) throws -> [String: String] {
        let listing = try run("/usr/bin/git", ["ls-tree", "-rz", tree], in: cwd)
        guard let paths = String(data: listing, encoding: .utf8) else { throw changedHere }
        var entries: [String: String] = [:]
        for line in paths.split(separator: "\0") {
            guard let tab = line.firstIndex(of: "\t") else { throw changedHere }
            entries[String(line.suffix(from: line.index(after: tab)))] = String(line.prefix(upTo: tab))
        }
        return entries
    }

    private static func validatePartial(_ current: [String: String], before: [String: String], after: [String: String]) throws {
        for path in Set(current.keys).union(before.keys).union(after.keys) {
            guard current[path] == before[path] || current[path] == after[path] else { throw changedHere }
        }
    }

    static let changedHere = Failure(
        "Files changed here while the task was online. Commit them or put them aside, then try Resume Here again."
    )

    // MARK: - Folder

    /// The folder's files that travel, by relative path: every file but
    /// those its .gitignore files (and the user's own excludes) leave out,
    /// as for a repository. Git reads them through a git folder of its own:
    /// the task's folder has none.
    static func files(of folder: URL) throws -> [String] { try listing(of: folder).files }

    /// Those files, and the repositories cloned there, whose own files don't travel.
    static func listing(of folder: URL) throws -> (files: [String], nested: [String]) {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try git(["init", "--quiet", scratch.path], in: folder.path)
        let listed = try run(
            "/usr/bin/git",
            ["--git-dir", scratch.appendingPathComponent(".git").path, "--work-tree", folder.path, "ls-files", "-z", "--others", "--exclude-standard"],
            in: folder.path, environment: ["GIT_TERMINAL_PROMPT": "0"]
        )
        let paths = String(decoding: listed, as: UTF8.self).split(separator: "\0").map(String.init).sorted()
        return (paths.filter { !$0.hasSuffix("/") }, paths.filter { $0.hasSuffix("/") }.map { String($0.dropLast()) })
    }

    /// The folder's travelling files as a tar.gz, their Mac metadata left out.
    static func archive(_ folder: URL) throws -> Data { try archive(files(of: folder), in: folder, within: .max) ?? Data() }

    /// `files` of `folder` as a tar.gz, nil past `limit` bytes.
    static func archive(_ files: [String], in folder: URL, within limit: Int) throws -> Data? {
        let list = files.joined(separator: "\0")
        return try runWithin(
            limit, "/usr/bin/tar", ["-czf", "-", "--no-mac-metadata", "-C", folder.path, "--null", "-T", "-"], in: folder.path, input: Data(list.utf8)
        )
    }

    /// The archive as it goes, in base64, refused past `limit` characters,
    /// before anything is sent.
    static func encoded(_ archive: Data, limit: Int = NiruxCloud.maxArchiveLength) throws -> String {
        guard base64Length(archive.count) <= limit else { throw Oversize(archive: archive.count, limit: limit) }
        return archive.base64EncodedString()
    }

    static func takeFolder(_ folder: URL) throws -> Taken {
        try Taken(commit: nil, head: nil, content: digest(of: folder), folderFiles: fingerprints(in: folder))
    }

    static func extract(_ archive: Data, to folder: URL) throws {
        try run("/usr/bin/tar", ["-xzf", "-", "-C", folder.path], in: folder.path, input: archive)
    }

    static func unpack(_ archive: Data, into folder: URL, taken: Taken) throws {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        try extract(archive, to: stage)
        try installFolder(stage, into: folder, taken: taken, retry: false)
    }

    /// Apply individual files atomically. A retry may encounter any subset already installed.
    static func installFolder(_ stage: URL, into folder: URL, taken: Taken, retry: Bool) throws {
        let fm = FileManager.default
        let folder = folder.resolvingSymlinksInPath()
        let after = try fingerprints(in: stage)
        let before = try taken.folderFiles ?? fingerprints(in: folder)
        if !retry {
            guard try isUnchanged(since: taken, in: folder.path) else { throw changedHere }
        }
        let removed = Set(before.keys).subtracting(after.keys)
        let paths = Set(before.keys).union(after.keys)
        var alreadyReplacedChildren: Set<String> = []
        for path in paths.sorted() {
            let target = folder.appendingPathComponent(path)
            let components = path.split(separator: "/")
            let parents = (1..<components.count).map { components.prefix($0).joined(separator: "/") }
            if retry, let parent = parents.first(where: { after[$0] != nil }),
               try fingerprintIfPresent(folder.appendingPathComponent(parent)) == after[parent] {
                alreadyReplacedChildren.insert(path)
                continue
            }
            // A file (possibly a link) becoming a directory must be removed before looking beneath it.
            if parents.contains(where: { removed.contains($0) && (try? fingerprintIfPresent(folder.appendingPathComponent($0))) != nil }) {
                continue
            }
            guard target.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path ==
                    target.deletingLastPathComponent().standardizedFileURL.path else { throw changedHere }
            let actual = try fingerprintIfPresent(target)
            guard actual == before[path] || (retry && actual == after[path]) else { throw changedHere }
            if after[path] != nil, isDirectory(target) {
                try checkDirectory(target, at: path, removing: removed)
            }
        }
        for path in removed.subtracting(alreadyReplacedChildren).sorted() {
            let target = folder.appendingPathComponent(path)
            if try fingerprintIfPresent(target) != nil { try fm.removeItem(at: target) }
        }
        for path in after.keys.sorted() {
            let target = folder.appendingPathComponent(path)
            guard try fingerprintIfPresent(target) != after[path] else { continue }
            if isDirectory(target) { try removeEmptyDirectories(target) }
            let parent = target.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let replacement = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: parent, create: true)
            defer { try? fm.removeItem(at: replacement) }
            let file = replacement.appendingPathComponent("file")
            try fm.copyItem(at: stage.appendingPathComponent(path), to: file)
            guard rename(file.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func checkDirectory(_ url: URL, at path: String, removing: Set<String>) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
            let child = url.appendingPathComponent(name)
            let relative = path + "/" + name
            if isDirectory(child) { try checkDirectory(child, at: relative, removing: removing) }
            else if !removing.contains(relative) { throw changedHere }
        }
    }

    private static func removeEmptyDirectories(_ url: URL) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
            let child = url.appendingPathComponent(name)
            guard isDirectory(child) else { throw changedHere }
            try removeEmptyDirectories(child)
        }
        guard rmdir(url.path) == 0 else { throw changedHere }
    }

    private static func fingerprints(in folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for path in try files(of: folder) {
            guard let value = try fingerprintIfPresent(folder.appendingPathComponent(path)) else { throw changedHere }
            result[path] = value
        }
        return result
    }

    private static func fingerprintIfPresent(_ url: URL) throws -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if (info.st_mode & S_IFMT) == S_IFLNK { return "link:" + (try FileManager.default.destinationOfSymbolicLink(atPath: url.path)) }
        if (info.st_mode & S_IFMT) == S_IFDIR { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw changedHere }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        return String(info.st_mode) + ":" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// SHA-256 over every travelling file's path and contents (a link's:
    /// where it points), in path order.
    static func digest(of folder: URL) throws -> String {
        var hash = SHA256()
        for path in try files(of: folder) {
            let file = folder.appendingPathComponent(path)
            hash.update(data: Data((path + "\0").utf8))
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) {
                hash.update(data: Data(("link\0" + target).utf8))
            } else {
                hash.update(data: try Data(contentsOf: file, options: .mappedIfSafe))
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Running

    static let identity = [
        "GIT_AUTHOR_NAME": "Nirux", "GIT_AUTHOR_EMAIL": "nirux@users.noreply.github.com",
        "GIT_COMMITTER_NAME": "Nirux", "GIT_COMMITTER_EMAIL": "nirux@users.noreply.github.com"
    ]

    /// Never waits on a prompt for credentials.
    @discardableResult
    static func git(_ arguments: [String], in cwd: String, environment: [String: String] = [:], timeout: TimeInterval = 120) throws -> String {
        let output = try run(
            "/usr/bin/git", arguments, in: cwd, environment: environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { $1 }, timeout: timeout
        )
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    static func run(
        _ tool: String, _ arguments: [String], in cwd: String, environment: [String: String] = [:], input: Data? = nil,
        timeout: TimeInterval = 600
    ) throws -> Data {
        try runWithin(.max, tool, arguments, in: cwd, environment: environment, input: input, timeout: timeout) ?? Data()
    }

    static func unfinished(_ name: String) -> Failure { Failure("\(name) didn’t finish.") }

    /// Nil past `limit` bytes of output.
    static func runWithin(
        _ limit: Int, _ tool: String, _ arguments: [String], in cwd: String, environment: [String: String] = [:], input: Data? = nil,
        timeout: TimeInterval = 600
    ) throws -> Data? {
        let name = (tool as NSString).lastPathComponent + " " + (arguments.first ?? "")
        let result = BoundedProcess.execute(
            executableURL: URL(fileURLWithPath: tool), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: cwd),
            environment: .inherited(adding: environment), standardInput: input, timeout: timeout, captureStandardError: true, maxStandardOutputBytes: limit
        )
        if result?.stop == .outputLimit { return nil }
        guard let result, let status = result.terminationStatus else { throw unfinished(name) }
        guard status == 0 else {
            let reason = String(decoding: result.standardError, as: UTF8.self).firstLine
            throw Failure("\(name) failed" + (reason.map { ": \($0)" } ?? "."))
        }
        return result.standardOutput
    }
}
