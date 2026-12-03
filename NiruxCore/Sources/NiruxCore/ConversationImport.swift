import Foundation

/// The import list: the conversations a scan found that Nirux doesn't
/// have yet, and the worktrees of their repositories, by repository, each
/// with whether it can come in as a task.
public struct ConversationImport: Equatable, Sendable {
    public enum Availability: Equatable, Sendable {
        case ready
        /// A live agent holds it, or may: resuming it here too would fork
        /// it silently (docs/design/outside-agents-probe.md).
        case openElsewhere
        /// Its folder is gone, and no repository was found to resume it in.
        case noFolder
    }

    public struct Row: Equatable, Sendable {
        public var conversation: FirstRunScan.Conversation
        public var availability: Availability
        /// Checked when the list opens.
        public var isPreselected: Bool
    }

    public struct Group: Equatable, Sendable {
        /// Its main checkout; nil for conversations in no repository.
        public var repository: String?
        public var rows: [Row]
        /// The most recently active first.
        public var worktrees: [WorktreeRow] = []
    }

    /// In the order of their newest conversation, those with worktrees
    /// only after them, the one without a repository last.
    public var groups: [Group]

    public var rows: [Row] { groups.flatMap(\.rows) }

    /// The newest ready conversations of the last two days are checked, a
    /// handful at most: each becomes a task with its own agent.
    public static let preselectedWindow: TimeInterval = 2 * 86_400
    public static let preselectedLimit = 6

    /// `scan`'s conversations and `worktrees` but the ones Nirux already
    /// has: a conversation `isKnown` says it has, a worktree with such a
    /// conversation or a folder `isKnownFolder` says it has.
    /// `openClaudeSessions`: see `openClaudeSessions(home:files:isRunning:)`.
    /// `codexHeldFiles`: the files running Codex processes hold open (each
    /// holds its thread's rollout as long as it runs), nil when Nirux can't
    /// tell: every Codex conversation may then be held.
    public static func list(
        _ scan: FirstRunScan, worktrees: [Worktree] = [], isKnown: (FirstRunScan.Conversation) -> Bool,
        isKnownFolder: (String) -> Bool = { _ in false }, openClaudeSessions: Set<String>, codexHeldFiles: Set<String>?, now: Date
    ) -> ConversationImport {
        var groups: [Group] = []
        var preselected = 0
        for conversation in scan.conversations where !isKnown(conversation) {
            let availability = availability(of: conversation, openClaudeSessions: openClaudeSessions, codexHeldFiles: codexHeldFiles)
            let isPreselected = availability == .ready && preselected < preselectedLimit
                && now.timeIntervalSince(conversation.lastActivity) <= preselectedWindow
            if isPreselected { preselected += 1 }
            let row = Row(conversation: conversation, availability: availability, isPreselected: isPreselected)
            if let index = groups.firstIndex(where: { $0.repository == conversation.repository }) {
                groups[index].rows.append(row)
            } else {
                groups.append(Group(repository: conversation.repository, rows: [row]))
            }
        }
        let newestFirst = worktrees.sorted { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
        for worktree in newestFirst where !isKnownFolder(worktree.path) && worktree.conversation.map(isKnown) != true {
            let held = worktree.conversation.map { openClaudeSessions.contains($0.sessionID) } == true
            let row = WorktreeRow(
                worktree: worktree, availability: held ? .openElsewhere : .ready,
                isQuiet: worktree.lastActivity.map { now.timeIntervalSince($0) >= quietAfter } ?? true
            )
            if let index = groups.firstIndex(where: { $0.repository == worktree.repository }) {
                groups[index].worktrees.append(row)
            } else {
                groups.append(Group(repository: worktree.repository, rows: [], worktrees: [row]))
            }
        }
        let (withRepository, without) = (groups.filter { $0.repository != nil }, groups.filter { $0.repository == nil })
        return ConversationImport(groups: withRepository + without)
    }

    static func availability(
        of conversation: FirstRunScan.Conversation, openClaudeSessions: Set<String>, codexHeldFiles: Set<String>?
    ) -> Availability {
        switch conversation.agent {
        case .claude where openClaudeSessions.contains(conversation.sessionID):
            return .openElsewhere
        case .codex where codexHeldFiles.map { $0.contains(conversation.transcriptPath.realPath ?? conversation.transcriptPath) } ?? true:
            return .openElsewhere
        default:
            return conversation.folderExists || conversation.repository != nil ? .ready : .noFolder
        }
    }

    /// The Claude conversations a running `claude` holds. Claude Code
    /// writes `~/.claude/sessions/<pid>.json` with the `sessionId` its
    /// process runs and when it started; a crash leaves the file behind, so
    /// `isRunning` says whether that pid still runs the process that
    /// started then.
    public static func openClaudeSessions(
        home: String, files: FileManager, isRunning: (_ pid: Int32, _ startedAt: Date) -> Bool
    ) -> Set<String> {
        let folder = home + "/.claude/sessions"
        let names = ((try? files.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".json") }
        return Set(names.compactMap { name in
            let path = folder + "/" + name
            guard let attributes = try? files.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? Int ?? .max) <= maxSessionFileBytes,
                  let data = files.contents(atPath: path),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let sessionID = object["sessionId"] as? String, let pid = object["pid"] as? Int,
                  let started = (object["startedAt"] as? Double).map({ Date(timeIntervalSince1970: $0 / 1000) })
                      ?? attributes[.modificationDate] as? Date,
                  isRunning(Int32(clamping: pid), started)
            else { return nil }
            return sessionID
        })
    }

    /// Claude Code reads no larger session file.
    static let maxSessionFileBytes = 262_144

    /// The top of the checkout `conversation` ran in, where Resume brings it
    /// back; nil without a repository. For a folder gone: a worktree
    /// `claude --worktree` made (`<repo>/.claude/worktrees/<name>`), else
    /// the checkout of the repository its nearest remaining parent is in
    /// (the main checkout, or a worktree still there), else the outermost
    /// folder gone, a removed worktree (`/code/web.feat-x` for
    /// `/code/web.feat-x/src`).
    public static func checkoutRoot(of conversation: FirstRunScan.Conversation, home: String, files: FileManager) -> String? {
        guard let repository = conversation.repository else { return nil }
        let locator = RepositoryLocator(home: home, files: files)
        var gone: [String] = []
        var path = (conversation.folder as NSString).standardizingPath
        while !locator.isDirectory(path) {
            gone.append(path)
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != path else { return repository }
            path = (parent as NSString).standardizingPath
        }
        guard let top = locator.checkoutTop(containing: path), locator.repository(of: top) == repository else {
            return gone.last ?? repository
        }
        let claudeWorktrees = top + "/.claude/worktrees"
        return gone.first { (($0 as NSString).deletingLastPathComponent as NSString).standardizingPath == claudeWorktrees } ?? top
    }
}

extension RepositoryLocator {
    /// The nearest folder holding `folder`, itself included, with a `.git`,
    /// stopping before the home folder and `/`.
    func checkoutTop(containing folder: String) -> String? {
        var path = folder
        while path != home, path != "/" {
            if files.fileExists(atPath: path + "/.git") { return path }
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != path else { return nil }
            path = parent
        }
        return nil
    }
}
