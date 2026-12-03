import Foundation

/// The import list: the conversations a scan found that Nirux doesn't
/// have yet, by repository, each with whether it can come in as a task.
public struct ConversationImport: Equatable, Sendable {
    public enum Availability: Equatable, Sendable {
        case ready
        /// A live agent may hold it: resuming it here too would fork it
        /// silently (docs/design/outside-agents-probe.md).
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
    }

    /// In the order of their newest conversation, the one without a
    /// repository last.
    public var groups: [Group]

    public var rows: [Row] { groups.flatMap(\.rows) }

    /// The newest ready conversations of the last two days are checked, a
    /// handful at most: each becomes a task with its own agent.
    public static let preselectedWindow: TimeInterval = 2 * 86_400
    public static let preselectedLimit = 6
    /// Codex leaves no record of the thread a process holds: one written
    /// this recently, while a `codex` runs, may still be open.
    public static let codexOpenWindow: TimeInterval = 15 * 60

    /// `scan`'s conversations but the ones `isKnown` says Nirux already
    /// has. `openClaudeSessions`: see `openClaudeSessions(home:files:isRunning:)`.
    public static func list(
        _ scan: FirstRunScan, isKnown: (FirstRunScan.Conversation) -> Bool, openClaudeSessions: Set<String>,
        codexRunning: Bool, now: Date
    ) -> ConversationImport {
        var groups: [Group] = []
        var preselected = 0
        for conversation in scan.conversations where !isKnown(conversation) {
            let availability = availability(of: conversation, openClaudeSessions: openClaudeSessions, codexRunning: codexRunning, now: now)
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
        let (withRepository, without) = (groups.filter { $0.repository != nil }, groups.filter { $0.repository == nil })
        return ConversationImport(groups: withRepository + without)
    }

    static func availability(
        of conversation: FirstRunScan.Conversation, openClaudeSessions: Set<String>, codexRunning: Bool, now: Date
    ) -> Availability {
        switch conversation.agent {
        case .claude where openClaudeSessions.contains(conversation.sessionID):
            return .openElsewhere
        case .codex where codexRunning && now.timeIntervalSince(conversation.lastActivity) <= codexOpenWindow:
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
}
