import CryptoKit
import Foundation

/// A task's code as it goes to Nirux Cloud and comes back. A repository
/// task travels as one commit on top of HEAD, made through a temporary
/// index, so the branch, the index and the files stay as they are; it holds
/// what `git add -A` stages: tracked files and untracked ones git doesn't
/// ignore (.env, build output, credentials stay on the Mac). A folder task
/// travels as a tar.gz of its folder.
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

    /// Past this, Cloudflare refuses the request (100 MB on its Free and
    /// Pro plans), the archive and the conversation together.
    static let maxUploadBytes = 90_000_000

    /// `nirux/online/<title>-<id>`, under the 255 bytes git takes.
    static func branch(title: String, taskID: String) -> String {
        let words = title.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
        return "nirux/online/" + String(words.prefix(48)) + (words.isEmpty ? "" : "-") + taskID.lowercased().prefix(8)
    }

    // MARK: - Repository

    /// origin as an https URL the server can clone, without credentials.
    static func originURL(in cwd: String) throws -> String {
        // As configured: an insteadOf rewrite is this Mac's own.
        guard let remote = try? git(["config", "--get", "remote.origin.url"], in: cwd), !remote.isEmpty else {
            throw Failure("This repository has no origin remote, so the server couldn’t clone it.")
        }
        if let repository = GitHubRepository.gitHubOwnerAndName(remoteURL: remote) {
            return "https://github.com/\(repository).git"
        }
        guard var parts = URLComponents(string: remote), parts.scheme == "https" else {
            throw Failure("origin isn’t an https or GitHub remote, so the server couldn’t clone it.")
        }
        parts.user = nil
        parts.password = nil
        return parts.string ?? remote
    }

    private static func withWorktreeIndex<T>(
        in cwd: String, seededFrom tree: String, _ body: ([String: String]) throws -> T
    ) throws -> T {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try git(["read-tree", tree], in: cwd, environment: environment)
        try git(["add", "--all"], in: cwd, environment: environment)
        return try body(environment)
    }

    static func tree(in cwd: String, seededFrom tree: String = "HEAD") throws -> String {
        try withWorktreeIndex(in: cwd, seededFrom: tree) { try git(["write-tree"], in: cwd, environment: $0) }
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
        guard let localBranch = taken.localBranch, try git(["symbolic-ref", "HEAD"], in: cwd) == localBranch else { throw changedHere }
        let head = try git(["rev-parse", "HEAD"], in: cwd)
        guard head == taken.head || (retry && head == tip) else { throw changedHere }
        let target = try git(["rev-parse", "\(tip)^{tree}"], in: cwd)
        let returned = try entries(in: target, cwd: cwd)
        // read-tree and update-ref commit separately. Only their recorded two index states are replayable.
        let indexInstalled = retry && (try? git(["diff", "--cached", "--quiet", tip, "--"], in: cwd)) != nil
        if !indexInstalled { try requireUnstaged(in: cwd) }
        let before = try entries(in: taken.content, cwd: cwd)
        if retry {
            try validatePartial(try entries(in: tree(in: cwd), cwd: cwd), before: before, after: returned)
        }
        let ignored = try run("/usr/bin/git", ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"], in: cwd)
        for path in String(decoding: ignored, as: UTF8.self).split(separator: "\0") {
            let parts = path.split(separator: "/")
            if (1...parts.count).contains(where: { returned[parts.prefix($0).joined(separator: "/")] != nil })
                || returned.keys.contains(where: { $0.hasPrefix(path + "/") }) { throw changedHere }
        }
        // Files that were untracked here belonged to the snapshot too. Its index lets checkout remove them.
        try withWorktreeIndex(in: cwd, seededFrom: taken.content) { index in
            let current = try git(["write-tree"], in: cwd, environment: index)
            if current != taken.content {
                guard retry else { throw changedHere }
                try validatePartial(try entries(in: current, cwd: cwd), before: before, after: returned)
            }
            try git(["read-tree", "--reset", "-u", tip], in: cwd, environment: index)
        }
        guard try tree(in: cwd, seededFrom: tip) == target,
              try git(["symbolic-ref", "HEAD"], in: cwd) == localBranch else { throw changedHere }
        try git(["read-tree", tip], in: cwd)
        try git(["update-ref", localBranch, tip, head], in: cwd)
        guard try isInstalled(tip, tree: target, branch: localBranch, in: cwd) else { throw changedHere }
    }

    private static func isInstalled(_ tip: String, tree target: String, branch: String, in cwd: String) throws -> Bool {
        try git(["symbolic-ref", "HEAD"], in: cwd) == branch && git(["rev-parse", "HEAD"], in: cwd) == tip
            && git(["diff", "--cached", "--quiet", tip, "--"], in: cwd).isEmpty && tree(in: cwd) == target
    }

    private static func entries(in tree: String, cwd: String) throws -> [String: String] {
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
    static func files(of folder: URL) throws -> [String] {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-git-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try git(["init", "--quiet", scratch.path], in: folder.path)
        let listed = try run(
            "/usr/bin/git",
            ["--git-dir", scratch.appendingPathComponent(".git").path, "--work-tree", folder.path, "ls-files", "-z", "--others", "--exclude-standard"],
            in: folder.path, environment: ["GIT_TERMINAL_PROMPT": "0"]
        )
        return String(decoding: listed, as: UTF8.self).split(separator: "\0").map(String.init).filter { !$0.hasSuffix("/") }.sorted()
    }

    /// The folder's travelling files as a tar.gz, their Mac metadata left out.
    static func archive(_ folder: URL) throws -> Data {
        let list = try files(of: folder).joined(separator: "\0")
        return try run(
            "/usr/bin/tar", ["-czf", "-", "--no-mac-metadata", "-C", folder.path, "--null", "-T", "-"], in: folder.path, input: Data(list.utf8)
        )
    }

    /// The archive as it goes, in base64, refused past `limit` characters,
    /// before anything is sent.
    static func encoded(_ archive: Data, limit: Int = NiruxCloud.maxArchiveLength) throws -> String {
        let encoded = archive.base64EncodedString()
        guard encoded.utf8.count > limit else { return encoded }
        let size = { (bytes: Int) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
        throw Failure("The folder is too large to send: its archive comes to \(size(archive.count)), and Nirux Cloud takes at most \(size(limit / 4 * 3)).")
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

    private static let identity = [
        "GIT_AUTHOR_NAME": "Nirux", "GIT_AUTHOR_EMAIL": "nirux@users.noreply.github.com",
        "GIT_COMMITTER_NAME": "Nirux", "GIT_COMMITTER_EMAIL": "nirux@users.noreply.github.com"
    ]

    /// Never waits on a prompt for credentials.
    @discardableResult
    private static func git(_ arguments: [String], in cwd: String, environment: [String: String] = [:], timeout: TimeInterval = 120) throws -> String {
        let output = try run(
            "/usr/bin/git", arguments, in: cwd, environment: environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { $1 }, timeout: timeout
        )
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private static func run(
        _ tool: String, _ arguments: [String], in cwd: String, environment: [String: String] = [:], input: Data? = nil,
        timeout: TimeInterval = 600
    ) throws -> Data {
        let name = (tool as NSString).lastPathComponent + " " + (arguments.first ?? "")
        guard let result = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: tool), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: cwd),
            environment: environment, standardInput: input, timeout: timeout, captureStandardError: true
        ) else { throw Failure("\(name) didn’t finish.") }
        guard result.terminationStatus == 0 else {
            let reason = String(decoding: result.standardError, as: UTF8.self).firstLine
            throw Failure("\(name) failed" + (reason.map { ": \($0)" } ?? "."))
        }
        return result.standardOutput
    }
}
