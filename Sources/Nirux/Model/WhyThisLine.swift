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

    /// A line a session of the space may have written: ✻ on hover. Its card
    /// is read when asked for.
    struct Mark: Codable, Equatable, Sendable {
        var line: Int
        var text: String
    }

    /// The page's `lineMarks` message (bridge.js `setLineMarks`).
    struct MarksMessage: Encodable, Sendable {
        var type = "lineMarks"
        let path: String
        let lines: [Mark]
    }

    /// The page's `lineCards` message: the card asked for, with the other
    /// lines its session wrote in that commit.
    struct Message: Encodable, Sendable {
        var type = "lineCards"
        let path: String
        let requestID: Int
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

    /// What a file's marks and cards start from: `git blame` and the ledger.
    /// Lines whose text the file holds more than once are left out: which of
    /// them a write made can't be told.
    private struct Blame {
        let repository: Repository
        let records: [AgentSessionRecord]
        /// Nil when git blame failed.
        let lines: [GitBlame.Line]?
        /// The checkouts' tops, as the agents named them and as git does.
        let roots: [String]
    }

    /// Nil when no session of the space worked in the file's repository.
    private static func blame(
        _ file: String, spaceID: String, stateDirectory: URL, cancellation: BoundedProcess.Cancellation
    ) -> Blame? {
        let folder = (file as NSString).deletingLastPathComponent
        guard let repository = repository(of: folder, cancellation: cancellation) else { return nil }
        let records = HistorySearch.ledgerRecords(spaceID: spaceID, stateDirectory: stateDirectory)
            .filter { $0.hasConversation && repository.holds($0) }
        guard !records.isEmpty else { return nil }
        let unique = lines(of: file, in: repository, cancellation: cancellation).map { blamed in
            let texts = blamed.map { LineMomentSearch.normalized($0.text) }
            let counts = Dictionary(texts.map { ($0, 1) }, uniquingKeysWith: +)
            return zip(blamed, texts).filter { $1.count >= LineMomentSearch.minimumLength && counts[$1] == 1 }.map(\.0)
        }
        let tops = [repository.top] + records.compactMap { $0.checkout?.worktreeRoot }
            + records.compactMap(\.cwd).filter { Repository.resolved($0) == repository.top }
        return Blame(repository: repository, records: records, lines: unique, roots: Array(Set(tops + tops.map(Repository.resolved))).sorted())
    }

    /// The lines of commits a session of the space was at work around: git
    /// and the ledger only, no conversation read; nil when git blame failed.
    /// Call it off the main thread.
    static func marks(file: String, spaceID: String, stateDirectory: URL, now: Date, cancellation: BoundedProcess.Cancellation) -> [Mark]? {
        guard let blame = blame(file, spaceID: spaceID, stateDirectory: stateDirectory, cancellation: cancellation) else { return [] }
        guard let lines = blame.lines else { return nil }
        return Dictionary(grouping: lines, by: \.commit).values
            .filter { !sessions(around: $0[0].authored, blame.records, in: blame.repository, now: now).isEmpty }
            .joined().map { Mark(line: $0.number, text: $0.text) }.sorted { $0.line < $1.line }
    }

    /// The card of the line that reads `text`, with the other lines of its
    /// commit the same session wrote. Of the sessions at work around the
    /// commit, one that wrote that line, then the one that wrote most of the
    /// commit's lines before it was first made, then most of them, then the
    /// likeliest (`sessions(around:)`). Reads their conversations, only
    /// when the user asks: call it off the main thread.
    static func cards(
        file: String, text: String, spaceID: String, stateDirectory: URL, now: Date, cancellation: BoundedProcess.Cancellation
    ) -> Cards {
        guard let blame = blame(file, spaceID: spaceID, stateDirectory: stateDirectory, cancellation: cancellation),
              let asked = blame.lines?.first(where: { $0.text == text }), let lines = blame.lines?.filter({ $0.commit == asked.commit })
        else { return Cards() }
        let targets = lines.map { LineMomentSearch.Target(line: $0.number, text: $0.text, path: $0.path, before: $0.committed) }
        // One of an amend's lines was written after.
        let firstMade = asked.authored?.addingTimeInterval(LineMomentSearch.commitSlack) ?? .distantFuture
        let archive = SpaceConversations.archive(spaceID: spaceID, stateDirectory: stateDirectory)
        var best: (score: (Int, Int, Int), record: AgentSessionRecord, search: LineMomentSearch, found: [Int: LineMoment])?
        for record in sessions(around: asked.authored, blame.records, in: blame.repository, now: now) {
            guard !cancellation.isCancelled else { return Cards() }
            guard let search = archive?.read(
                sessionID: record.sessionID, transcriptPath: record.transcriptPath,
                into: LineMomentSearch(targets: targets, roots: blame.roots), isCancelled: { cancellation.isCancelled }
            ) else { continue }
            let found = search.found
            // Sessions not at work together (a line not committed yet) wrote
            // different lines of one "commit".
            let score = (found[asked.number] == nil ? 0 : 1, found.values.filter { ($0.time ?? .distantPast) <= firstMade }.count, found.count)
            if !found.isEmpty, best.map({ score > $0.score }) ?? true { best = (score, record, search, found) }
        }
        guard let best, !cancellation.isCancelled else { return Cards() }
        let (record, search) = (best.record, best.search)
        var cards = Cards()
        var indexes: [Moment: Int] = [:]
        for line in lines {
            guard let moment = best.found[line.number] else { continue }
            // A wrong pull request is worse than none: the session's own only
            // when it linked none.
            let pullRequest = line.pullRequest.map { LineMomentSearch.PullRequest(number: $0, url: nil) } ?? moment.pullRequest
                ?? (search.pullRequests.isEmpty ? record.pullRequest.map { .init(number: $0.number, url: $0.url) } : nil)
            let card = Moment(
                task: record.workspaceTitle ?? search.title ?? record.name, time: moment.time?.timeIntervalSince1970,
                quote: moment.quote.map { $0.count > maxQuoteLength ? "…" + $0.suffix(maxQuoteLength) : $0 },
                quoteIsThinking: moment.quoteIsThinking, pullRequest: pullRequest?.number,
                pullRequestURL: pullRequest.flatMap {
                    url(of: $0, record: record, known: search.pullRequests + [moment.pullRequest].compactMap { $0 })
                },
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
        of pullRequest: LineMomentSearch.PullRequest, record: AgentSessionRecord, known: [LineMomentSearch.PullRequest]
    ) -> String? {
        if let url = known.first(where: { $0.number == pullRequest.number })?.url { return url }
        if let known = record.pullRequest, known.number == pullRequest.number { return known.url }
        // `host/owner/name`
        return record.checkout?.repository.map { "https://\($0)/pull/\(pullRequest.number)" }
    }

    /// A file git doesn't track yet is all lines not committed.
    private static func lines(of file: String, in repository: Repository, cancellation: BoundedProcess.Cancellation) -> [GitBlame.Line]? {
        let blame = ["-c", "core.quotePath=false", "blame", "--porcelain", "--", file]
        if let porcelain = git(blame, in: repository.top, maxBytes: 16 << 20, cancellation: cancellation) {
            return GitBlame.parse(porcelain: porcelain)
        }
        guard !cancellation.isCancelled,
              git(["ls-files", "--error-unmatch", "--", file], in: repository.top, maxBytes: 64 << 10, cancellation: cancellation) == nil,
              let text = try? String(contentsOfFile: file, encoding: .utf8)
        else { return nil }
        let path = Repository.resolved(file)
        return GitBlame.notCommitted(text, path: path.hasPrefix(repository.top + "/") ? String(path.dropFirst(repository.top.count + 1)) : path)
    }

    static func repository(of folder: String, cancellation: BoundedProcess.Cancellation? = nil) -> Repository? {
        guard let output = git(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"], in: folder, maxBytes: 64 << 10, cancellation: cancellation
        )
        else { return nil }
        let lines = output.split(separator: "\n").map(String.init)
        guard lines.count == 2 else { return nil }
        let common = lines[1]
        return Repository(top: lines[0], mainCheckout: common.hasSuffix("/.git") ? String(common.dropLast("/.git".count)) : nil)
    }

    /// No lazy fetch: a partial clone's blame would download what it lacks.
    private static let gitEnvironment = GitDetect.readOnlyEnvironment.merging(["GIT_NO_LAZY_FETCH": "1"]) { _, new in new }

    private static func git(_ arguments: [String], in folder: String, maxBytes: Int, cancellation: BoundedProcess.Cancellation?) -> String? {
        guard let outcome = BoundedProcess.execute(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: arguments,
            currentDirectoryURL: URL(fileURLWithPath: folder), environment: .inherited(adding: gitEnvironment),
            timeout: gitTimeout, captureStandardError: false, maxStandardOutputBytes: maxBytes, cancellation: cancellation
        ), outcome.stop == nil, outcome.terminationStatus == 0 else { return nil }
        return String(data: outcome.standardOutput, encoding: .utf8)
    }
}
