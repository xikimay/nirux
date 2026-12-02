import Foundation

/// "Why This Line?": for each line of a file, the moment an agent of the
/// space wrote it, with its own words then, found in its conversation as
/// Claude or Nirux (ConversationArchive) keeps it. No model: git blame, the
/// ledger and one read of each conversation. See "Why This Line?" in
/// docs/design/projects.md.
enum WhyThisLine {
    /// What the editor shows under a line.
    struct Card: Codable, Equatable, Sendable {
        var line: Int
        /// The line as committed: other text in the editor is a change since.
        var text: String
        var task: String?
        /// Epoch seconds.
        var time: TimeInterval?
        var quote: String?
        var quoteIsThinking: Bool
        var turns: Int
        var pullRequest: Int?
        var pullRequestURL: String?
        var sessionID: String
        var messageID: String
    }

    /// The sessions read for one commit: the closest in time, then the
    /// shortest (a task's over a Lead's that runs all day).
    static let sessionsPerCommit = 4
    static let maxConversations = 12
    /// A commit further from every session's work isn't searched.
    static let maxDistance: TimeInterval = 14 * 86_400
    /// A line not committed yet: sessions of its checkout this recent.
    static let uncommittedWindow: TimeInterval = 86_400
    static let gitTimeout: TimeInterval = 15

    /// As git names it: symbolic links resolved.
    struct Repository: Equatable {
        let top: String
        let mainCheckout: String?

        static func resolved(_ path: String) -> String { (path as NSString).resolvingSymlinksInPath }

        func isCheckout(of record: AgentSessionRecord) -> Bool {
            record.checkout.map { Self.resolved($0.worktreeRoot) == top } ?? false
        }

        func holds(_ record: AgentSessionRecord) -> Bool {
            guard let checkout = record.checkout else {
                return record.cwd.map(Self.resolved).map { $0 == top || $0.hasPrefix(top + "/") } ?? false
            }
            return isCheckout(of: record) || mainCheckout != nil && checkout.mainCheckout.map(Self.resolved) == mainCheckout
        }
    }

    /// Runs git and reads conversations: call it off the main thread.
    static func cards(file: String, spaceID: String, stateDirectory: URL, now: Date) -> [Card] {
        let folder = (file as NSString).deletingLastPathComponent
        guard let repository = repository(of: folder),
              let porcelain = git(["blame", "--porcelain", "--", file], in: repository.top, maxBytes: 16 << 20)
        else { return [] }
        let records = HistorySearch.ledgerRecords(spaceID: spaceID, stateDirectory: stateDirectory)
            .filter { $0.hasConversation && repository.holds($0) }
        let blamed = GitBlame.parse(porcelain: porcelain)
        guard !records.isEmpty, !blamed.isEmpty else { return [] }

        let fileName = (file as NSString).lastPathComponent
        var candidates: [String: [AgentSessionRecord]] = [:]
        var targets: [String: [LineMomentSearch.Target]] = [:]
        for (commit, lines) in Dictionary(grouping: blamed, by: \.commit) {
            let sessions = sessions(around: lines[0].time, records, in: repository, now: now)
            candidates[commit] = sessions
            for session in sessions {
                targets[session.sessionID, default: []] += lines.map { .init(line: $0.number, text: $0.text, before: $0.time) }
            }
        }
        let archive = SpaceConversations.archive(spaceID: spaceID, stateDirectory: stateDirectory)
        var searches: [String: LineMomentSearch] = [:]
        for (sessionID, lines) in targets.sorted(by: { ($0.value.count, $1.key) > ($1.value.count, $0.key) }).prefix(maxConversations) {
            let record = records.first { $0.sessionID == sessionID }
            let search = LineMomentSearch(fileName: fileName, targets: lines)
            searches[sessionID] = archive?.read(sessionID: sessionID, transcriptPath: record?.transcriptPath, into: search)
        }

        return blamed.compactMap { line in
            let found = (candidates[line.commit] ?? []).compactMap { record in
                searches[record.sessionID].flatMap { search in search.found[line.number].map { (record, search, $0) } }
            }
            // A session's edit over another's script holding the line.
            guard let (record, search, moment) = found.first(where: { $0.2.wrote }) ?? found.first else { return nil }
            let pullRequest = line.pullRequest.map { LineMomentSearch.PullRequest(number: $0, url: nil) }
                ?? moment.pullRequest ?? record.pullRequest.map { .init(number: $0.number, url: $0.url) }
            return Card(
                line: line.number, text: line.text, task: record.workspaceTitle ?? search.title ?? record.name,
                time: moment.time?.timeIntervalSince1970, quote: moment.quote, quoteIsThinking: moment.quoteIsThinking,
                turns: moment.turns, pullRequest: pullRequest?.number,
                pullRequestURL: pullRequest.flatMap { url(of: $0, record: record, known: [moment.pullRequest, search.pullRequest]) },
                sessionID: record.sessionID, messageID: moment.messageID
            )
        }
    }

    /// The sessions that may have written a commit's lines, most likely
    /// first; for a line not committed yet, the latest of its checkout.
    static func sessions(around time: Date?, _ records: [AgentSessionRecord], in repository: Repository, now: Date) -> [AgentSessionRecord] {
        func end(_ record: AgentSessionRecord) -> TimeInterval { record.endedAt ?? record.lastActivityAt }
        guard let time = time?.timeIntervalSince1970 else {
            return Array(records.filter { repository.isCheckout(of: $0) && now.timeIntervalSince1970 - end($0) <= uncommittedWindow }
                .sorted { end($0) > end($1) }.prefix(sessionsPerCommit))
        }
        func distance(_ record: AgentSessionRecord) -> TimeInterval {
            time < record.startedAt ? record.startedAt - time : max(0, time - end(record))
        }
        func duration(_ record: AgentSessionRecord) -> TimeInterval { end(record) - record.startedAt }
        return Array(records.filter { distance($0) <= maxDistance }
            .sorted { (distance($0), duration($0), $0.sessionID) < (distance($1), duration($1), $1.sessionID) }
            .prefix(sessionsPerCommit))
    }

    private static func url(
        of pullRequest: LineMomentSearch.PullRequest, record: AgentSessionRecord, known: [LineMomentSearch.PullRequest?]
    ) -> String? {
        if let url = known.compactMap({ $0 }).first(where: { $0.number == pullRequest.number })?.url { return url }
        if let known = record.pullRequest, known.number == pullRequest.number { return known.url }
        // `host/owner/name`
        return record.checkout?.repository.map { "https://\($0)/pull/\(pullRequest.number)" }
    }

    static func repository(of folder: String) -> Repository? {
        guard let output = git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"], in: folder, maxBytes: 64 << 10)
        else { return nil }
        let lines = output.split(separator: "\n").map(String.init)
        guard lines.count == 2 else { return nil }
        let common = lines[1]
        return Repository(top: lines[0], mainCheckout: common.hasSuffix("/.git") ? String(common.dropLast("/.git".count)) : nil)
    }

    private static func git(_ arguments: [String], in folder: String, maxBytes: Int) -> String? {
        guard let outcome = BoundedProcess.execute(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: arguments,
            currentDirectoryURL: URL(fileURLWithPath: folder), environment: .inherited(adding: GitDetect.readOnlyEnvironment),
            timeout: gitTimeout, captureStandardError: false, maxStandardOutputBytes: maxBytes
        ), outcome.terminationStatus == 0 else { return nil }
        return String(data: outcome.standardOutput, encoding: .utf8)
    }
}
