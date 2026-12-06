import Foundation

/// What a first launch finds on this Mac: the agents installed, the
/// conversations the user had with them in the last days, the repositories
/// those ran in and their worktrees. Read from the files the agents write;
/// no agent CLI runs, no git runs, nothing is written.
public struct FirstRunScan: Equatable, Sendable {
    public enum Agent: String, CaseIterable, Sendable {
        case claude, codex, agy, grok
    }

    /// A conversation the user had with an agent, kept on disk. Scripted
    /// runs (`claude -p`, the Agent SDK, `codex exec`, Codex as an MCP
    /// server) and subagents aren't listed.
    public struct Conversation: Equatable, Sendable {
        public var agent: Agent
        public var sessionID: String
        public var transcriptPath: String
        /// The folder it ran in.
        public var folder: String
        /// False once the folder is gone; true for one in a folder macOS
        /// guards, which the scan doesn't open.
        public var folderExists: Bool
        /// The branch it started on, when the folder was a checkout.
        public var branch: String?
        /// The main checkout of the repository the folder is in, or was in
        /// (`RepositoryLocator`). Never the home folder.
        public var repository: String?
        /// Claude Code's title: the one the user gave, else its own, as the
        /// latest found at either end of the transcript. Claude Code writes
        /// its titles again as a conversation goes on (none of 98 real
        /// transcripts had another in the middle).
        public var title: String?
        public var lastActivity: Date

        public init(
            agent: Agent, sessionID: String, transcriptPath: String, folder: String, folderExists: Bool,
            branch: String?, repository: String?, title: String?, lastActivity: Date
        ) {
            self.agent = agent
            self.sessionID = sessionID
            self.transcriptPath = transcriptPath
            self.folder = folder
            self.folderExists = folderExists
            self.branch = branch
            self.repository = repository
            self.title = title
            self.lastActivity = lastActivity
        }
    }

    /// A repository some conversation ran in, with its linked worktrees on
    /// disk.
    public struct Repository: Equatable, Sendable {
        /// Its main checkout.
        public var root: String
        public var worktrees: [String]

        public init(root: String, worktrees: [String]) {
            self.root = root
            self.worktrees = worktrees
        }
    }

    public var installedAgents: [Agent]
    /// Newest first.
    public var conversations: [Conversation]
    /// In the order of their newest conversation.
    public var repositories: [Repository]
    /// Agent processes running anywhere on the Mac when the scan ran.
    public var runningAgents: Int

    public init(installedAgents: [Agent], conversations: [Conversation], repositories: [Repository], runningAgents: Int) {
        self.installedAgents = installedAgents
        self.conversations = conversations
        self.repositories = repositories
        self.runningAgents = runningAgents
    }

    /// How far back a conversation counts as recent.
    public static let recentWindow: TimeInterval = 7 * 24 * 3600

    /// The scan of `home` through `files`, as of `now`. `installedAgents`
    /// and `runningAgents` come from the caller, which knows where a
    /// terminal finds the CLIs. Reads the
    /// edges of each recent transcript, usually a few kilobytes and at most
    /// `headLimit` from its start: call it off the main thread.
    public static func reading(
        home: String, now: Date, files: FileManager, installedAgents: [Agent] = [], runningAgents: Int = 0
    ) -> FirstRunScan {
        let since = now.addingTimeInterval(-recentWindow)
        let locator = RepositoryLocator(home: home, files: files)
        let found = claudeConversations(home: home, since: since, files: files)
            + codexConversations(home: home, since: since, now: now, files: files)
        struct RepoKey: Hashable { let folder: String; let branch: String? }
        var repoCache: [RepoKey: String?] = [:]
        var dirCache: [String: Bool] = [:]
        let conversations = found.map { found in
            // A folder macOS guards is named from its path: opening it
            // would ask the user for access.
            let guarded = locator.isGuarded(found.folder)
            let exists: Bool
            if guarded {
                exists = true
            } else if let cached = dirCache[found.folder] {
                exists = cached
            } else {
                let checked = locator.isDirectory(found.folder)
                dirCache[found.folder] = checked
                exists = checked
            }
            let repoKey = RepoKey(folder: found.folder, branch: found.branch)
            let repo: String?
            if let cached = repoCache[repoKey] {
                repo = cached
            } else {
                let computed = guarded
                    ? locator.namedRepository(of: found.folder, branch: found.branch)
                    : locator.repository(of: found.folder, branch: found.branch)
                repoCache[repoKey] = computed
                repo = computed
            }
            return Conversation(
                agent: found.agent, sessionID: found.sessionID, transcriptPath: found.path, folder: found.folder,
                folderExists: exists, branch: found.branch,
                repository: repo,
                title: found.title, lastActivity: found.modified
            )
        }.sorted { $0.lastActivity > $1.lastActivity }
        var roots: [String] = []
        for root in conversations.compactMap(\.repository) where !roots.contains(root) { roots.append(root) }
        return FirstRunScan(
            installedAgents: installedAgents, conversations: conversations,
            repositories: roots.map { Repository(root: $0, worktrees: locator.isGuarded($0) ? [] : locator.worktrees(of: $0)) },
            runningAgents: runningAgents
        )
    }
}

// MARK: - Transcripts

extension FirstRunScan {
    struct Found {
        var agent: Agent
        var sessionID: String
        var path: String
        var folder: String
        var branch: String?
        var title: String?
        var modified: Date
    }

    /// The bytes read from each end of a transcript for its titles.
    static let edgeBytes = 64 * 1024
    /// Where a transcript's line naming its folder must end: a first prompt
    /// holding images is megabytes long. A conversation whose line ends
    /// past this isn't listed.
    static let headLimit = 16 * 1024 * 1024

    private static let cwdMarker = Data("\"cwd\"".utf8)
    private static let titleMarker = Data("-title\"".utf8)

    /// `~/.claude/projects/<folder>/<session>.jsonl`, changed since `since`.
    static func claudeConversations(home: String, since: Date, files: FileManager, projects isIncluded: (String) -> Bool = { _ in true }) -> [Found] {
        let projects = home + "/.claude/projects"
        let folders = PosixDirectory.list(projects).compactMap { entry in
            isIncluded(entry.name) ? projects + "/" + entry.name : nil
        }
        return recentFiles(in: folders, since: since, files: files, named: { $0.hasSuffix(".jsonl") }).compactMap { path, modified in
            let slash = path.lastIndex(of: "/")
            let fileName = slash.map { path[path.index(after: $0)...] } ?? path[...]
            let sessionID = fileName.hasSuffix(".jsonl") ? String(fileName.dropLast(6)) : String(fileName)
            guard let scanned = scanClaudeFile(path: path, sessionID: sessionID) else { return nil }
            return Found(
                agent: .claude, sessionID: sessionID, path: path, folder: scanned.folder,
                branch: scanned.branch, title: scanned.title, modified: modified
            )
        }
    }

    /// Single-open pass capturing sessionId-matched cwd, fallback cwd, and head/tail titles.
    private static func scanClaudeFile(path: String, sessionID: String) -> (folder: String, branch: String?, title: String?)? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        let fileSize = Int(info.st_size)

        var matched: [String: Any]?
        var fallback: [String: Any]?
        var headChunk = Data()
        var pending = Data()
        var offset = 0
        var chunkBuf = Data(count: min(edgeBytes, max(1, fileSize)))

        while offset < headLimit && offset < fileSize && matched == nil {
            let wanted = min(edgeBytes, fileSize - offset)
            let n = chunkBuf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, wanted, off_t(offset)) }
            guard n > 0 else { break }
            let slice = chunkBuf.prefix(n)
            if offset == 0 { headChunk = Data(slice) }
            offset += n
            let scanStart = pending.endIndex
            pending.append(slice)
            let reachedEOF = offset >= fileSize
            if !reachedEOF, pending.firstIndex(of: 0x0A, from: scanStart) == nil { continue }

            var lineStart = pending.startIndex
            while let nl = pending.firstIndex(of: 0x0A, from: lineStart) {
                let line = pending[lineStart..<nl]
                if line.contains(Self.cwdMarker),
                   let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   obj["cwd"] is String {
                    if fallback == nil { fallback = obj }
                    if obj["sessionId"] as? String == sessionID {
                        matched = obj
                        break
                    }
                }
                lineStart = pending.index(after: nl)
            }
            if matched != nil { break }
            if reachedEOF && lineStart < pending.endIndex {
                let line = pending[lineStart...]
                if line.contains(Self.cwdMarker),
                   let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   obj["cwd"] is String {
                    if fallback == nil { fallback = obj }
                    if obj["sessionId"] as? String == sessionID { matched = obj }
                }
            }
            if lineStart < pending.endIndex {
                pending.removeSubrange(..<lineStart)
            } else {
                pending.removeAll(keepingCapacity: true)
            }
        }

        guard let first = matched ?? fallback,
              let folder = first["cwd"] as? String,
              first["isSidechain"] as? Bool != true,
              (first["entrypoint"] as? String)?.hasPrefix("sdk-") != true
        else { return nil }

        var lastCustom: String?
        var lastAI: String?
        func collectTitles(in data: Data) {
            data.forEachLine { line in
                guard line.contains(Self.titleMarker),
                      let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                else { return }
                if let custom = obj["customTitle"] as? String { lastCustom = custom }
                if let ai = obj["aiTitle"] as? String { lastAI = ai }
            }
        }
        collectTitles(in: headChunk)
        if fileSize > edgeBytes {
            let tailStart = fileSize - edgeBytes
            var tailBuf = Data(count: edgeBytes)
            let n = tailBuf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, edgeBytes, off_t(tailStart)) }
            if n > 0 { collectTitles(in: tailBuf.prefix(n)) }
        }
        let branch = (first["gitBranch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (folder, branch, lastCustom ?? lastAI)
    }

    /// `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` changed since `since`;
    /// the first line holds the session. Gregorian dates, a day either side
    /// of the window, whatever time zone named the folders.
    static func codexConversations(home: String, since: Date, now: Date, files: FileManager) -> [Found] {
        let calendar = Calendar(identifier: .gregorian)
        var days: [String] = []
        var day = calendar.startOfDay(for: since.addingTimeInterval(-86400))
        while day <= now.addingTimeInterval(86400) {
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            if let year = parts.year, let month = parts.month, let dayOfMonth = parts.day {
                days.append(String(format: "%@/.codex/sessions/%04d/%02d/%02d", home, year, month, dayOfMonth))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return recentFiles(in: days, since: since, files: files, named: { $0.hasPrefix("rollout-") && $0.hasSuffix(".jsonl") }).compactMap { path, modified in
            guard let meta = firstJSONLine(of: path, containing: "\"session_meta\"", where: { $0["type"] as? String == "session_meta" }),
                  let payload = meta["payload"] as? [String: Any],
                  let folder = payload["cwd"] as? String, let sessionID = payload["id"] as? String,
                  isInteractive(codexSource: payload["source"])
            else { return nil }
            let branch = (payload["git"] as? [String: Any])?["branch"] as? String
            return Found(agent: .codex, sessionID: sessionID, path: path, folder: folder, branch: branch, title: nil, modified: modified)
        }
    }

    /// Codex reads a missing source as an editor's; `exec`, `mcp` and
    /// objects (`{"subagent": …}`) are scripted.
    static func isInteractive(codexSource source: Any?) -> Bool {
        guard let source else { return true }
        guard let name = source as? String else { return false }
        return !["exec", "mcp"].contains(name)
    }

    /// Regular files directly in `folders` whose name passes, changed since
    /// `since`.
    static func recentFiles(in folders: [String], since: Date, files: FileManager, named: (String) -> Bool) -> [(String, Date)] {
        let sinceSecs = since.timeIntervalSince1970
        var out: [(String, Date)] = []
        for folder in folders {
            for entry in PosixDirectory.list(folder) where named(entry.name) {
                let path = folder + "/" + entry.name
                guard let st = FileStatus(path), st.isFile, st.modifiedAt >= sinceSecs else { continue }
                out.append((path, Date(timeIntervalSince1970: st.modifiedAt)))
            }
        }
        return out
    }

    /// The first or last `edgeBytes` of a regular file; empty when it can't
    /// be read.
    static func read(_ path: String, fromEnd: Bool) -> Data {
        guard let handle = FileHandle(forReadingAtPath: path) else { return Data() }
        defer { try? handle.close() }
        if fromEnd {
            guard let size = try? handle.seekToEnd(), size > UInt64(edgeBytes) else { return Data() }
            try? handle.seek(toOffset: size - UInt64(edgeBytes))
        }
        return (try? handle.read(upToCount: edgeBytes)) ?? Data()
    }

    /// The first whole line of the file holding `needle` that parses to an
    /// object `accept` takes, within `headLimit` bytes.
    static func firstJSONLine(of path: String, containing needle: String, where accept: ([String: Any]) -> Bool) -> [String: Any]? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let marker = Data(needle.utf8)
        var pending = Data()
        var buf = Data(count: edgeBytes)
        var consumed = 0
        while consumed < headLimit {
            let n = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress, edgeBytes, off_t(consumed)) }
            let isEOF = n <= 0
            if n > 0 {
                consumed += n
                let scanStart = pending.endIndex
                pending.append(buf.prefix(n))
                if pending.firstIndex(of: 0x0A, from: scanStart) == nil { continue }
            }
            var start = pending.startIndex
            while let nl = pending.firstIndex(of: 0x0A, from: start) {
                let line = pending[start..<nl]
                if line.contains(marker),
                   let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   accept(object) { return object }
                start = pending.index(after: nl)
            }
            if isEOF {
                if start < pending.endIndex {
                    let line = pending[start...]
                    if line.contains(marker),
                       let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                       accept(object) { return object }
                }
                return nil
            }
            if start < pending.endIndex {
                pending.removeSubrange(..<start)
            } else {
                pending.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }

    /// The whole lines of `data` holding `needle`, as JSON objects.
    static func jsonLines(_ data: Data, containing needle: String) -> [[String: Any]] {
        let marker = Data(needle.utf8)
        var out: [[String: Any]] = []
        data.forEachLine { line in
            if line.contains(marker),
               let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                out.append(obj)
            }
        }
        return out
    }
}

// MARK: - Repositories

/// Finds a folder's repository from the `.git` entries on disk, without
/// running git.
struct RepositoryLocator {
    let home: String
    let files: FileManager
    /// What macOS asks the user about before an app opens anything there:
    /// Desktop, Documents, Downloads, iCloud Drive, cloud providers' folders
    /// and other volumes. The locator never touches them.
    let guardedFolders: [String]

    init(home: String, files: FileManager) {
        let home = (home as NSString).standardizingPath
        self.home = home
        self.files = files
        guardedFolders = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"]
            .map { home + "/" + $0 } + ["/Volumes"]
    }

    func isGuarded(_ path: String) -> Bool {
        let path = (path as NSString).standardizingPath
        return guardedFolders.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// A guarded folder's repository from its path alone: a folder an
    /// agent ran on a branch is a checkout, a Nirux worktree's name leads
    /// to its main checkout. Nil without a branch.
    func namedRepository(of folder: String, branch: String?) -> String? {
        guard let branch else { return nil }
        let folder = (folder as NSString).standardizingPath
        let suffix = "." + branch.replacingOccurrences(of: "/", with: "-")
        return folder.hasSuffix(suffix) && folder.count > suffix.count ? String(folder.dropLast(suffix.count)) : folder
    }

    func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return files.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The main checkout holding `folder`, looked up from its nearest
    /// remaining parent and stopping before the home folder and `/`. A
    /// folder gone from disk may have been a worktree beside the main
    /// checkout, named after the branch `folder` started on.
    func repository(of folder: String, branch: String? = nil) -> String? {
        var path = (folder as NSString).standardizingPath
        while !isDirectory(path) {
            if let branch, let main = checkout(beside: path, branch: branch) { return main }
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != path else { return nil }
            path = (parent as NSString).standardizingPath
        }
        while path != home, path != "/" {
            let dotGit = path + "/.git"
            if isDirectory(dotGit) { return path }
            if files.fileExists(atPath: dotGit) { return mainCheckout(linkedBy: dotGit) }
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != path else { return nil }
            path = parent
        }
        return nil
    }

    /// Nirux's worktrees: `<main checkout>.<branch>`, the branch's slashes
    /// as dashes (as `HistorySearch.Scope` finds them).
    private func checkout(beside folder: String, branch: String) -> String? {
        let suffix = "." + branch.replacingOccurrences(of: "/", with: "-")
        guard folder.hasSuffix(suffix), folder.count > suffix.count else { return nil }
        let main = String(folder.dropLast(suffix.count))
        return isDirectory(main + "/.git") ? (main as NSString).standardizingPath : nil
    }

    /// A linked worktree's `.git` file names its folder in the main
    /// repository's `.git/worktrees`, whose `commondir` leads back to
    /// that `.git`. Without one (a submodule, a separate git dir), the
    /// checkout is its own main one. Nil when its git dir is gone (a moved
    /// repository, a removed submodule) and for a bare repository.
    func mainCheckout(linkedBy dotGitFile: String) -> String? {
        guard let text = read(dotGitFile),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let checkout = (dotGitFile as NSString).deletingLastPathComponent
        let gitDir = resolve(line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines), from: checkout)
        // A git dir in a guarded folder, named from its path.
        if isGuarded(gitDir) {
            guard let admin = gitDir.range(of: "/.git/worktrees/") else { return checkout }
            return String(gitDir[..<admin.lowerBound])
        }
        guard isDirectory(gitDir) else { return nil }
        guard let common = read(gitDir + "/commondir") else { return checkout }
        let commonDir = resolve(common.trimmingCharacters(in: .whitespacesAndNewlines), from: gitDir)
        guard (commonDir as NSString).lastPathComponent == ".git" else { return nil }
        return (commonDir as NSString).deletingLastPathComponent
    }

    /// The linked worktrees still on disk, from `.git/worktrees/*/gitdir`.
    func worktrees(of root: String) -> [String] {
        let admin = root + "/.git/worktrees"
        return ((try? files.contentsOfDirectory(atPath: admin)) ?? []).compactMap { name in
            guard let text = read(admin + "/" + name + "/gitdir") else { return nil }
            let dotGit = resolve(text.trimmingCharacters(in: .whitespacesAndNewlines), from: admin + "/" + name)
            let worktree = (dotGit as NSString).deletingLastPathComponent
            return isGuarded(worktree) || isDirectory(worktree) ? worktree : nil
        }.sorted()
    }

    private func read(_ path: String) -> String? {
        files.contents(atPath: path).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func resolve(_ path: String, from folder: String) -> String {
        ((path.hasPrefix("/") ? path : folder + "/" + path) as NSString).standardizingPath
    }
}
