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

    /// The worktree as a tree object, through a temporary index seeded from
    /// HEAD (so only what changed is hashed again).
    static func tree(in cwd: String) throws -> String {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try git(["read-tree", "HEAD"], in: cwd, environment: environment)
        try git(["add", "--all"], in: cwd, environment: environment)
        return try git(["write-tree"], in: cwd, environment: environment)
    }

    /// The snapshot commit, its parent HEAD.
    static func take(in cwd: String) throws -> Taken {
        let head = try git(["rev-parse", "HEAD"], in: cwd)
        let tree = try tree(in: cwd)
        let commit = try git(
            ["commit-tree", tree, "-p", head, "-m", "Nirux Cloud: the work in progress as the task went online"],
            in: cwd, environment: identity
        )
        return Taken(commit: commit, head: head, content: tree)
    }

    /// Pushes the snapshot as `branch` on origin, over an older one of its own.
    static func push(_ commit: String, to branch: String, in cwd: String) throws {
        try git(["push", "--quiet", "origin", "+\(commit):refs/heads/\(branch)"], in: cwd, timeout: 600)
    }

    static func deleteBranch(_ branch: String, in cwd: String) throws {
        try git(["push", "--quiet", "origin", "--delete", branch], in: cwd, timeout: 120)
    }

    /// Whether the code here is still what went online.
    static func isUnchanged(since taken: Taken, in cwd: String) throws -> Bool {
        guard let head = taken.head else { return try digest(of: URL(fileURLWithPath: cwd)) == taken.content }
        return try git(["rev-parse", "HEAD"], in: cwd) == head && tree(in: cwd) == taken.content
    }

    /// Brings the commits made online into the worktree, which must still
    /// be the snapshot: an ancestor of what is fetched, so moving the
    /// branch to it loses nothing. Ignored files stay as they are.
    static func bringBack(_ branch: String, taken: Taken, in cwd: String) throws {
        guard let commit = taken.commit else { throw Failure("This task went online as a folder.") }
        try git(["fetch", "--quiet", "origin", "refs/heads/\(branch)"], in: cwd, timeout: 600)
        let tip = try git(["rev-parse", "FETCH_HEAD"], in: cwd)
        guard try isUnchanged(since: taken, in: cwd) else { throw changedHere }
        try git(["merge-base", "--is-ancestor", commit, tip], in: cwd)
        try git(["reset", "--quiet", "--hard", tip], in: cwd)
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

    /// Puts the folder back as `archive` holds it, which must still be what
    /// went online here: files deleted online go, ignored ones stay.
    static func unpack(_ archive: Data, into folder: URL, taken: Taken) throws {
        guard try digest(of: folder) == taken.content else { throw changedHere }
        let unpacked = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: unpacked) }
        try run("/usr/bin/tar", ["-xzf", "-", "-C", unpacked.path], in: unpacked.path, input: archive)
        let kept = try files(of: unpacked)
        for gone in Set(try files(of: folder)).subtracting(kept) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(gone))
        }
        // What the server's .gitignore leaves out (its build output) stays there.
        for path in kept {
            let target = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: unpacked.appendingPathComponent(path), to: target)
        }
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
