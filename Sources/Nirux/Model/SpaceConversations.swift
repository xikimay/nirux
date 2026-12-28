import Foundation

/// The app's side of ConversationArchive: which conversations each space
/// keeps. See "Conversations kept by Nirux" in docs/design/projects.md.
enum SpaceConversations {
    /// Claude Code's `cleanupPeriodDays` when unset.
    static let claudeDefaultDays: Double = 30

    static func archive(
        spaceID: String, stateDirectory: URL, retention: TimeInterval = ConversationArchive.defaultRetention
    ) -> ConversationArchive? {
        SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory).map { ConversationArchive(spaceFolder: $0, retention: retention) }
    }

    /// A year, or less when the user's or the managed settings.json tell
    /// Claude Code to keep transcripts less than its default 30 days
    /// (`cleanupPeriodDays`). Claude ignores anything but a whole number of
    /// days from 1, and so does this. A settings.json linked from a dotfiles
    /// folder is read where the link points.
    static func retention(
        home: String, environment: [String: String],
        managedSettings: String = "/Library/Application Support/ClaudeCode/managed-settings.json"
    ) -> TimeInterval {
        let files = [
            (ProjectMemory.configDirectory(home: home, environment: environment) as NSString).appendingPathComponent("settings.json"),
            managedSettings
        ]
        let days = files.compactMap { path -> Double? in
            guard let url = AgentHookInstaller.resolvingSymlinks(URL(fileURLWithPath: path)),
                  let data = RegularFileRead.read(url, maxBytes: 1 << 20).contents,
                  let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return nil }
            guard let days = settings["cleanupPeriodDays"] as? NSNumber, CFGetTypeID(days) != CFBooleanGetTypeID(),
                  days.doubleValue >= 1, days.doubleValue == days.doubleValue.rounded() else { return nil }
            return days.doubleValue
        }
        return days.filter { $0 < claudeDefaultDays }.map { $0 * 86_400 }.min() ?? ConversationArchive.defaultRetention
    }

    /// The spaces with a folder.
    static func spaceIDs(stateDirectory: URL) -> [String] {
        let projects = stateDirectory.appendingPathComponent("projects", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []).sorted()
    }

    /// One pass over every space: the prompted Claude sessions of its ledger
    /// are copied once quiet, old copies go, and the messages the history
    /// search reads are brought up to date (`ConversationMessages`). A session in two spaces'
    /// files (it moved with its workspace) is kept where it was last active
    /// with a transcript known, and only there. A space whose "Keep
    /// conversations" is off gets no copy; its old ones still expire.
    static func keep(stateDirectory: URL, retention: TimeInterval, now: Date) -> [String: ConversationArchive.Pass] {
        let spaceIDs = spaceIDs(stateDirectory: stateDirectory)
        var listed: [String: [AgentSessionRecord]] = [:]
        var latest: [String: (spaceID: String, record: AgentSessionRecord)] = [:]
        for spaceID in spaceIDs {
            listed[spaceID] = HistorySearch.ledgerRecords(spaceID: spaceID, stateDirectory: stateDirectory).filter {
                $0.hasConversation && $0.transcriptPath?.hasSuffix(".jsonl") == true
            }
            for record in listed[spaceID] ?? [] {
                if let kept = latest[record.sessionID], kept.record.lastActivityAt >= record.lastActivityAt { continue }
                latest[record.sessionID] = (spaceID, record)
            }
        }
        var passes: [String: ConversationArchive.Pass] = [:]
        for spaceID in spaceIDs {
            guard let archive = archive(spaceID: spaceID, stateDirectory: stateDirectory, retention: retention) else { continue }
            let keeps = SpaceDefaultsStore.defaults(forSpace: spaceID, stateDirectory: stateDirectory).keepsConversationCopies
            let transcripts = latest.values.filter { keeps && $0.spaceID == spaceID }.compactMap { entry in
                entry.record.transcriptPath.map { ConversationArchive.Transcript(sessionID: entry.record.sessionID, path: $0) }
            }
            var pass = archive.update(transcripts, now: now)
            if keeps { pass.messages = ConversationMessages.update(archive, live: pass.live) }
            passes[spaceID] = pass
        }
        // A moved session's former copy goes once the space it is kept in has one.
        for spaceID in spaceIDs {
            let movedAway = (listed[spaceID] ?? []).map(\.sessionID).filter { sessionID in
                guard let keptIn = latest[sessionID]?.spaceID, keptIn != spaceID,
                      let copy = archive(spaceID: keptIn, stateDirectory: stateDirectory)?.copyURL(sessionID: sessionID)
                else { return false }
                return FileManager.default.fileExists(atPath: copy.path)
            }
            guard !movedAway.isEmpty, let archive = archive(spaceID: spaceID, stateDirectory: stateDirectory) else { continue }
            passes[spaceID]?.deleted += archive.delete(sessionIDs: movedAway)
        }
        return passes
    }
}
