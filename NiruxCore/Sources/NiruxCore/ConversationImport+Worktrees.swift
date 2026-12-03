import Foundation

extension ConversationImport {
    /// A linked worktree of a repository the scan found, which no
    /// conversation of the last 7 days ran in: it comes in where it is, as
    /// a task of its own (Claude Desktop's and Conductor's included).
    public struct Worktree: Equatable, Sendable {
        public var path: String
        /// Its main checkout.
        public var repository: String
        /// Nil on a detached HEAD.
        public var branch: String?
        /// Its newest Claude conversation, found by its folder; not one run
        /// through the SDK, which the scan leaves out.
        public var conversation: FirstRunScan.Conversation?
        /// The latest of what git records in it (commits, checkouts,
        /// staging) and of its conversation; nil when nothing says.
        public var lastActivity: Date?

        public init(path: String, repository: String, branch: String?, conversation: FirstRunScan.Conversation?, lastActivity: Date?) {
            self.path = path
            self.repository = repository
            self.branch = branch
            self.conversation = conversation
            self.lastActivity = lastActivity
        }
    }

    public struct WorktreeRow: Equatable, Sendable {
        public var worktree: Worktree
        /// `.openElsewhere` while a `claude` holds its conversation.
        public var availability: Availability
        /// Without activity for `quietAfter`: said, never removed.
        public var isQuiet: Bool
    }

    public static let quietAfter: TimeInterval = 30 * 86_400
    /// How far back a worktree's conversation is looked for.
    public static let worktreeConversationWindow: TimeInterval = 90 * 86_400

    /// The linked worktrees of `scan`'s repositories that none of its
    /// conversations ran in, and none of `knownFolders` (where Nirux has a
    /// workspace or a session, any form of their paths) is in, read from
    /// the files git and Claude Code write. Reads the edges of their
    /// transcripts: call it off the main thread.
    public static func worktrees(
        of scan: FirstRunScan, knownFolders: [String] = [], home: String, now: Date, files: FileManager
    ) -> [Worktree] {
        let locator = RepositoryLocator(home: home, files: files)
        let taken = scan.conversations.map(\.folder.comparablePath) + Set(knownFolders).map(\.comparablePath)
        let quiet = scan.repositories.flatMap { repository in
            // Open reads again from the list's scan: a worktree removed since stays out.
            repository.worktrees.filter { worktree in
                let place = worktree.comparablePath
                return locator.isDirectory(worktree) && !taken.contains { contains(place, $0) }
            }.map { (repository.root, $0) }
        }
        let projects = Set(quiet.flatMap { claudeProjectNames(of: $0.1) })
        let found = projects.isEmpty ? [] : FirstRunScan.claudeConversations(
            home: home, since: now.addingTimeInterval(-worktreeConversationWindow), files: files
        ) { name in projects.contains { name == $0 || name.hasPrefix($0 + "-") } }.map { ($0, $0.folder.comparablePath) }
        return quiet.map { root, path in
            let place = path.comparablePath
            let conversation = found.filter { contains(place, $0.1) }.map(\.0).max { $0.modified < $1.modified }
                .map { found in
                    FirstRunScan.Conversation(
                        agent: found.agent, sessionID: found.sessionID, transcriptPath: found.path, folder: found.folder,
                        folderExists: locator.isDirectory(found.folder), branch: found.branch, repository: root,
                        title: found.title, lastActivity: found.modified
                    )
                }
            let admin = locator.adminDirectory(ofWorktree: path)
            let recorded = admin.flatMap { admin in
                ["logs/HEAD", "index", "HEAD"].compactMap { (try? files.attributesOfItem(atPath: admin + "/" + $0))?[.modificationDate] as? Date }.max()
            }
            return Worktree(
                path: path, repository: root, branch: admin.flatMap(locator.branch(inAdminDirectory:)),
                conversation: conversation, lastActivity: [recorded, conversation?.lastActivity].compactMap { $0 }.max()
            )
        }
    }

    /// Whether `path` is `folder` or inside it; both `comparablePath`s.
    static func contains(_ folder: String, _ path: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    /// The names Claude Code (2.1.335) gives `folder`'s conversations
    /// folder under `~/.claude/projects`, but for the hash it adds past 200
    /// characters: its path, every UTF-16 unit but an ASCII letter or digit
    /// made a dash, the first 200 kept; as given and as the kernel reports
    /// it (`/private/var/…` for `/var/…`).
    static func claudeProjectNames(of folder: String) -> Set<String> {
        let dash = UInt16(UInt8(ascii: "-"))
        return Set([folder, folder.realPath].compactMap { $0 }.map { path in
            String(decoding: path.utf16.prefix(200).map { unit in
                Unicode.Scalar(unit).map { $0.isASCII && CharacterSet.alphanumerics.contains($0) } == true ? unit : dash
            }, as: UTF16.self)
        })
    }
}

extension RepositoryLocator {
    /// A linked worktree's folder in its repository's `.git/worktrees`,
    /// named by its `.git` file.
    func adminDirectory(ofWorktree worktree: String) -> String? {
        guard let text = try? String(contentsOfFile: worktree + "/.git", encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let admin = ((path.hasPrefix("/") ? path : worktree + "/" + path) as NSString).standardizingPath
        return isDirectory(admin) ? admin : nil
    }

    /// The branch an admin folder's `HEAD` is on; nil when detached.
    func branch(inAdminDirectory admin: String) -> String? {
        guard let head = try? String(contentsOfFile: admin + "/HEAD", encoding: .utf8) else { return nil }
        let prefix = "ref: refs/heads/"
        let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : nil
    }
}
