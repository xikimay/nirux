import Foundation

/// "Why This Line?": for each line of a file, the moment an agent of the
/// space wrote it, with its own words then, found in its conversation as
/// Claude or Nirux (ConversationArchive) keeps it. No model: git blame, the
/// ledger and one read of each conversation. See "Why This Line?" in
/// docs/design/projects.md.
enum WhyThisLine {
    /// A moment that wrote lines of the file, sent once however many.
    struct Moment: Codable, Equatable, Hashable, Sendable {
        var task: String?
        /// Epoch seconds.
        var time: TimeInterval?
        /// Its end when longer than `maxQuoteLength`.
        var quote: String?
        var quoteIsThinking: Bool
        var pullRequest: Int?
        var pullRequestURL: String?
        var sessionID: String
        var messageID: String
    }

    /// A line an agent wrote: what the editor shows under it.
    struct Line: Codable, Equatable, Sendable {
        var line: Int
        /// As blamed: other text in the editor is a change since.
        var text: String
        /// Its index in `Cards.moments`.
        var moment: Int
        /// The turns of the conversation that wrote it.
        var turns: Int
    }

    struct Cards: Codable, Equatable, Sendable {
        var moments: [Moment] = []
        var lines: [Line] = []
    }

    /// The page's `lineCards` message (bridge.js `setLineCards`).
    struct Message: Encodable, Sendable {
        var type = "lineCards"
        let path: String
        let cards: Cards
    }

    /// The words just before a write are its end's.
    static let maxQuoteLength = 4000
    /// The sessions at work when a commit was written may all have written
    /// it: up to this many, the shortest first (a task's before a Lead's
    /// that runs all day).
    static let sessionsAtWork = 8
    /// A commit no session was at work for: the closest this many.
    static let closestSessions = 4
    /// A commit this close to a session's work is in it (clocks, a commit
    /// just after the turn ended).
    static let workSlack: TimeInterval = 300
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

        /// As `git rev-parse` does (`realpath`): `/tmp` is `/private/tmp`.
        static func resolved(_ path: String) -> String {
            guard let real = realpath(path, nil) else { return path }
            defer { free(real) }
            return String(cString: real)
        }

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
    static func cards(file: String, spaceID: String, stateDirectory: URL, now: Date) -> Cards {
        let folder = (file as NSString).deletingLastPathComponent
        guard let repository = repository(of: folder) else { return Cards() }
        let records = HistorySearch.ledgerRecords(spaceID: spaceID, stateDirectory: stateDirectory)
            .filter { $0.hasConversation && repository.holds($0) }
        guard !records.isEmpty, let blamed = blame(file, in: repository), !blamed.isEmpty else { return Cards() }
        // As the agents named them, and as git does.
        let tops = [repository.top] + records.compactMap { $0.checkout?.worktreeRoot }
            + records.compactMap(\.cwd).filter { Repository.resolved($0) == repository.top }
        let roots = Array(Set(tops + tops.map(Repository.resolved))).sorted()

        let commits = Dictionary(grouping: blamed, by: \.commit)
        var candidates: [String: [AgentSessionRecord]] = [:]
        var targets: [String: [LineMomentSearch.Target]] = [:]
        for (commit, lines) in commits {
            let sessions = sessions(around: lines[0].authored, records, in: repository, now: now)
            candidates[commit] = sessions
            for session in sessions {
                targets[session.sessionID, default: []] += lines.map {
                    .init(line: $0.number, text: $0.text, path: $0.path, before: $0.committed)
                }
            }
        }
        // Each commit's likeliest session, the commits with the most lines
        // first, then each one's next.
        let order = commits.keys.sorted { (commits[$0]?.count ?? 0, $1) > (commits[$1]?.count ?? 0, $0) }
        var chosen: [String] = []
        for rank in 0..<sessionsAtWork {
            for commit in order {
                guard let sessions = candidates[commit], rank < sessions.count, chosen.count < maxConversations,
                      !chosen.contains(sessions[rank].sessionID)
                else { continue }
                chosen.append(sessions[rank].sessionID)
            }
        }
        let archive = SpaceConversations.archive(spaceID: spaceID, stateDirectory: stateDirectory)
        var searches: [String: LineMomentSearch] = [:]
        for sessionID in chosen {
            let record = records.first { $0.sessionID == sessionID }
            let search = LineMomentSearch(targets: targets[sessionID] ?? [], roots: roots)
            searches[sessionID] = archive?.read(sessionID: sessionID, transcriptPath: record?.transcriptPath, into: search)
        }
        let foundBySession = searches.mapValues(\.found)

        var cards = Cards()
        var indexes: [Moment: Int] = [:]
        for line in blamed {
            let found = (candidates[line.commit] ?? []).compactMap { record in
                searches[record.sessionID].flatMap { search in foundBySession[record.sessionID]?[line.number].map { (record, search, $0) } }
            }
            // The last write before the commit was first made; one of an
            // amend's lines was written after.
            let firstMade = line.authored?.addingTimeInterval(LineMomentSearch.commitSlack) ?? .distantFuture
            let before = found.filter { ($0.2.time ?? .distantPast) <= firstMade }
            guard let (record, search, moment) = (before.isEmpty ? found : before)
                .max(by: { ($0.2.time ?? .distantPast) < ($1.2.time ?? .distantPast) }) else { continue }
            let pullRequest = line.pullRequest.map { LineMomentSearch.PullRequest(number: $0, url: nil) }
                ?? moment.pullRequest ?? record.pullRequest.map { .init(number: $0.number, url: $0.url) }
            let card = Moment(
                task: record.workspaceTitle ?? search.title ?? record.name, time: moment.time?.timeIntervalSince1970,
                quote: moment.quote.map { $0.count > maxQuoteLength ? "…" + $0.suffix(maxQuoteLength) : $0 },
                quoteIsThinking: moment.quoteIsThinking, pullRequest: pullRequest?.number,
                pullRequestURL: pullRequest.flatMap { url(of: $0, record: record, known: [moment.pullRequest, search.pullRequest]) },
                sessionID: record.sessionID, messageID: moment.messageID
            )
            let index = indexes[card] ?? cards.moments.count
            if index == cards.moments.count {
                indexes[card] = index
                cards.moments.append(card)
            }
            cards.lines.append(Line(line: line.number, text: line.text, moment: index, turns: moment.turns))
        }
        return cards
    }

    /// The sessions that may have written a commit's lines; for a line not
    /// committed yet, the latest of its checkout. A session still open is
    /// at work until `now` during a turn, else until its last activity.
    static func sessions(around time: Date?, _ records: [AgentSessionRecord], in repository: Repository, now: Date) -> [AgentSessionRecord] {
        let now = now.timeIntervalSince1970
        func end(_ record: AgentSessionRecord) -> TimeInterval {
            record.endedAt ?? ([.working, .waiting].contains(record.status) ? now : record.lastActivityAt)
        }
        guard let time = time?.timeIntervalSince1970 else {
            return Array(records.filter { repository.isCheckout(of: $0) && now - end($0) <= uncommittedWindow }
                .sorted { end($0) > end($1) }.prefix(closestSessions))
        }
        func distance(_ record: AgentSessionRecord) -> TimeInterval {
            time < record.startedAt ? record.startedAt - time : max(0, time - end(record))
        }
        func rank(_ record: AgentSessionRecord) -> (Int, TimeInterval, String) {
            distance(record) <= workSlack ? (0, end(record) - record.startedAt, record.sessionID) : (1, distance(record), record.sessionID)
        }
        let ranked = records.filter { distance($0) <= maxDistance }.sorted { rank($0) < rank($1) }
        let atWork = ranked.prefix { distance($0) <= workSlack }
        return Array(atWork.isEmpty ? ranked.prefix(closestSessions) : atWork.prefix(sessionsAtWork))
    }

    private static func url(
        of pullRequest: LineMomentSearch.PullRequest, record: AgentSessionRecord, known: [LineMomentSearch.PullRequest?]
    ) -> String? {
        if let url = known.compactMap({ $0 }).first(where: { $0.number == pullRequest.number })?.url { return url }
        if let known = record.pullRequest, known.number == pullRequest.number { return known.url }
        // `host/owner/name`
        return record.checkout?.repository.map { "https://\($0)/pull/\(pullRequest.number)" }
    }

    /// A file git doesn't track yet is all lines not committed.
    private static func blame(_ file: String, in repository: Repository) -> [GitBlame.Line]? {
        if let porcelain = git(["blame", "--porcelain", "--", file], in: repository.top, maxBytes: 16 << 20) {
            return GitBlame.parse(porcelain: porcelain)
        }
        guard git(["ls-files", "--error-unmatch", "--", file], in: repository.top, maxBytes: 64 << 10) == nil,
              let text = try? String(contentsOfFile: file, encoding: .utf8)
        else { return nil }
        let path = Repository.resolved(file)
        return GitBlame.notCommitted(text, path: path.hasPrefix(repository.top + "/") ? String(path.dropFirst(repository.top.count + 1)) : path)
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
