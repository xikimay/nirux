import Foundation

/// The app's side of ConversationArchive: which conversations each space
/// keeps. See "Conversations" in docs/design/projects.md.
enum SpaceConversations {
    static func archive(spaceID: String, stateDirectory: URL) -> ConversationArchive? {
        SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory).map(ConversationArchive.init(spaceFolder:))
    }

    /// One pass over every space: the prompted Claude sessions of its ledger
    /// are copied once quiet, and old copies go. A session in two spaces'
    /// files (it moved with its workspace) is kept where it was last active.
    static func keep(stateDirectory: URL, now: Date) -> [String: ConversationArchive.Pass] {
        let projects = stateDirectory.appendingPathComponent("projects", isDirectory: true)
        let spaceIDs = ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []).sorted()
        var latest: [String: (spaceID: String, record: AgentSessionRecord)] = [:]
        for spaceID in spaceIDs {
            for record in HistorySearch.ledgerRecords(spaceID: spaceID, stateDirectory: stateDirectory) where record.hasConversation {
                if let kept = latest[record.sessionID], kept.record.lastActivityAt >= record.lastActivityAt { continue }
                latest[record.sessionID] = (spaceID, record)
            }
        }
        let bySpace = Dictionary(grouping: latest.values, by: \.spaceID)
        var passes: [String: ConversationArchive.Pass] = [:]
        for spaceID in spaceIDs {
            guard let archive = archive(spaceID: spaceID, stateDirectory: stateDirectory) else { continue }
            let transcripts = (bySpace[spaceID] ?? []).compactMap { entry -> ConversationArchive.Transcript? in
                guard let path = entry.record.transcriptPath, path.hasSuffix(".jsonl") else { return nil }
                return ConversationArchive.Transcript(sessionID: entry.record.sessionID, path: path)
            }
            passes[spaceID] = archive.update(transcripts, now: now)
        }
        return passes
    }
}
