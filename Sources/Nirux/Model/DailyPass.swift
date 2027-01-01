import Foundation
import os

/// The daily pass (docs/design/daily-pass.md): what happened in a space
/// since its last pass, which its Lead reads (`daily_pass`) to propose
/// the rules that would have prevented the friction (`propose_rule`).
/// Nirux gathers the facts and the Lead judges them: nothing here changes
/// the brief.
enum DailyPass {
    /// A message typed this long after it was sent, or still waiting, was
    /// held.
    static let heldAfter = MissionEventCLI.instructionHeldNotice
    /// Under the 50,000 characters past which Claude Code saves an MCP
    /// result to a file.
    static let maxCharacters = 40_000
    /// What one section lists at most.
    static let maxItems = 30
    static let maxWhyLength = 300
    static let maxQuoteLength = 160
    static let maxAnswerLength = 300
    /// The sightings a kind lists at most.
    static let maxSightings = 6

    struct Window: Codable, Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval

        func contains(_ time: TimeInterval?) -> Bool {
            guard let time else { return false }
            return time >= start && time <= end
        }
    }

    // MARK: - GitHub

    /// A pull request merged in the window, as `gh pr list` gives it.
    struct MergedPullRequest: Equatable, Sendable {
        var number: Int
        var title: String
        var branch: String
        var mergedAt: TimeInterval
        /// Its body's Why, on one line.
        var why: String?
        /// The headlines of its commits that name a review round.
        var roundCommits: [String]
        /// The highest round they name.
        var rounds: Int
    }

    /// A workflow run started again (`gh run list`'s attempt past 1).
    struct Rerun: Equatable, Sendable {
        var id: Int
        var attempt: Int
        var branch: String
        var workflow: String
        var conclusion: String
        /// When its latest attempt started.
        var startedAt: TimeInterval
    }

    /// What GitHub said of one of the space's repositories.
    struct RepositoryReport: Equatable, Sendable {
        /// `owner/name`.
        var name: String
        /// The space's folders it is the base remote of: a review recorded
        /// in one counts for its pull requests.
        var folders: [String] = []
        var merged: [MergedPullRequest] = []
        /// Every pull request merged since the window's start, or since the
        /// oldest read of a task's open one when that came first: what a
        /// sidebar that stopped reading doesn't know yet.
        var mergedLately: Set<Int> = []
        var reruns: [Rerun] = []
        /// Why part of it couldn't be read.
        var problems: [String] = []
        /// A read failed that may work next time: the next pass reads the
        /// window again.
        var readsAgain = false
    }

    /// Past 49, gh's query (each commit's authors) passes GitHub's 500,000
    /// nodes and is refused.
    static let mergedLimit = 40
    /// How long before the window a run that is rerun in it may have
    /// started: `--created` reads a run's first attempt.
    static let rerunReach: TimeInterval = 2 * 86_400

    /// A failed gh call, as the merge queue reads it: no answer (no
    /// network yet, a timeout, a 5xx) or a rate limit may pass; anything
    /// GitHub or gh said (signed out, refused) holds until someone acts.
    static func mayPassLater(_ failure: GitHub.CLI.Failure) -> Bool {
        switch failure {
        case .noAnswer, .rateLimited, .secondaryRateLimit: return true
        case .ghMissing, .notSignedIn, .refused, .unreadable: return false
        }
    }

    /// Reads GitHub may answer next time, counted per space: three in a
    /// row at most, then the window is marked read all the same (one that
    /// never moves shows the same facts every day).
    struct Rereads: Equatable, Sendable {
        static let limit = 3
        private(set) var count = 0

        /// Whether this read is read again.
        mutating func readsAgain(_ wanted: Bool) -> Bool {
            guard wanted else {
                count = 0
                return false
            }
            count += 1
            return count < Self.limit
        }
    }

    static func mergedArguments(repository: String, since: TimeInterval) -> [String] {
        [
            "pr", "list", "--repo", "\(GitHub.host)/\(repository)", "--state", "merged", "--search", "merged:>=\(isoTime(since)) sort:updated-desc",
            "--json", "number,title,headRefName,mergedAt,body,commits", "--limit", "\(mergedLimit)"
        ]
    }

    /// Numbers only: a long reach costs GitHub little.
    static func mergedNumbersArguments(repository: String, since: TimeInterval) -> [String] {
        [
            "pr", "list", "--repo", "\(GitHub.host)/\(repository)", "--state", "merged", "--search", "merged:>=\(isoTime(since)) sort:updated-desc",
            "--json", "number", "--limit", "500"
        ]
    }

    /// Nil when `data` isn't a JSON list.
    static func mergedNumbers(_ data: Data) -> [Int]? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [Any]).map { list in list.compactMap { ($0 as? [String: Any])?["number"] as? Int } }
    }

    static func runArguments(repository: String, since: TimeInterval) -> [String] {
        [
            "run", "list", "--repo", "\(GitHub.host)/\(repository)", "--created", ">=" + isoTime(since - rerunReach),
            "--json", GitHub.WorkflowRun.fields, "--limit", "1000"
        ]
    }

    /// The space's GitHub repositories, each with the folders whose base
    /// remote names it, in order; and, for each folder whose remote
    /// couldn't be read (git or ssh didn't answer), a report that reads
    /// the window again.
    static func repositories(
        from remotes: [(folder: String, read: GitHubBaseRemote.Read)]
    ) -> (gitHub: [(name: String, folders: [String])], unread: [RepositoryReport]) {
        var gitHub: [(name: String, folders: [String])] = []
        var unread: [RepositoryReport] = []
        for (folder, read) in remotes {
            switch read {
            case .gitHub(let name, _):
                if let index = gitHub.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    gitHub[index].folders.append(folder)
                } else {
                    gitHub.append((name, [folder]))
                }
            case .unread:
                let name = (folder as NSString).lastPathComponent
                unread.append(RepositoryReport(
                    name: name, folders: [folder], problems: ["its remote couldn’t be read (git or ssh didn’t answer)"], readsAgain: true
                ))
            case .noRemote, .notGitHub, .notARepository:
                continue
            }
        }
        return (gitHub, unread)
    }

    /// Each repository's pull requests merged and runs rerun in the
    /// window, the repositories read at once: the call's wait doesn't grow
    /// with their number. Never on the main thread.
    static func readGitHub(
        _ repositories: [String], window: Window, mergedSince: TimeInterval? = nil, gh: GitHub.CLI.Runner
    ) -> [RepositoryReport] {
        let reports = OSAllocatedUnfairLock(initialState: [Int: RepositoryReport]())
        DispatchQueue.concurrentPerform(iterations: repositories.count) { index in
            let report = readGitHub(repositories[index], window: window, mergedSince: mergedSince, gh: gh)
            reports.withLock { $0[index] = report }
        }
        return reports.withLock { found in repositories.indices.compactMap { found[$0] } }
    }

    private static func readGitHub(_ name: String, window: Window, mergedSince: TimeInterval?, gh: GitHub.CLI.Runner) -> RepositoryReport {
        var report = RepositoryReport(name: name)
        func parsed<Value>(_ what: String, _ arguments: [String], _ parse: (Data) -> Value?, inWindow: Bool = true) -> Value? {
            let answer = gh(.init(arguments, maxStandardOutputBytes: 8_000_000)).flatMap(\.result)
            switch answer.flatMap({ data in parse(data).map(Result.success) ?? .failure(.unreadable(output: data)) }) {
            case .success(let value):
                return value
            case .failure(let failure):
                report.problems.append("\(what): " + (AgentText.clean(failure.message, maxLength: 300) ?? ""))
                if inWindow && mayPassLater(failure) { report.readsAgain = true }
                return nil
            }
        }
        if let merged = parsed("merged pull requests", mergedArguments(repository: name, since: window.start), mergedPullRequests) {
            report.merged = merged.filter { window.contains($0.mergedAt) }
            report.mergedLately = Set(merged.map(\.number))
            if merged.count >= mergedLimit {
                report.problems.append("only the \(mergedLimit) most recently updated merged pull requests were read")
            }
        }
        if let mergedSince, mergedSince < window.start,
           let numbers = parsed("pull requests merged before the window", mergedNumbersArguments(repository: name, since: mergedSince),
                                mergedNumbers, inWindow: false) {
            report.mergedLately.formUnion(numbers)
        }
        if let runs = parsed("workflow runs", runArguments(repository: name, since: window.start), reruns) {
            report.reruns = runs.filter { window.contains($0.startedAt) }
        }
        return report
    }

    /// Nil when `data` isn't a JSON list; an entry missing its number,
    /// title or merge time is left out.
    static func mergedPullRequests(_ data: Data) -> [MergedPullRequest]? {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return list.compactMap { item -> MergedPullRequest? in
            guard let json = item as? [String: Any], let number = json["number"] as? Int, let title = json["title"] as? String,
                  let mergedAt = (json["mergedAt"] as? String).flatMap(time(fromISO:))
            else { return nil }
            let headlines = (json["commits"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["messageHeadline"] as? String }
            let rounds = headlines.filter { roundNumber($0) != nil }
            return MergedPullRequest(
                number: number, title: AgentText.clean(title, maxLength: 200) ?? "", branch: json["headRefName"] as? String ?? "",
                mergedAt: mergedAt, why: PullRequestBody.why(json["body"] as? String ?? "", maxLength: maxWhyLength),
                roundCommits: rounds, rounds: rounds.compactMap(roundNumber).max() ?? 0
            )
        }.sorted { $0.mergedAt < $1.mergedAt }
    }

    /// The runs started again; nil when gh's list can't be read.
    static func reruns(_ data: Data) -> [Rerun]? {
        GitHub.parseWorkflowRuns(data)?.compactMap { run in
            guard run.attempt > 1, let startedAt = run.startedAt else { return nil }
            return Rerun(
                id: run.id, attempt: run.attempt, branch: run.headBranch ?? "", workflow: run.workflowName ?? "",
                conclusion: run.conclusion ?? "running", startedAt: startedAt.timeIntervalSince1970
            )
        }
    }

    /// A headline's "round N" that names a review round: "review round
    /// 2", "the Lead's round 1", "round 2 review", "round 1 of the floors",
    /// and this repository's "the Lead's review of #586, round 1"; never
    /// "round 60 seconds up". At most `maxRound`.
    static let maxRound = 10
    static func roundNumber(_ headline: String) -> Int? {
        let words = headline.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for index in words.indices.dropLast() where words[index] == "round" {
            guard let number = Int(words[index + 1]), (1...maxRound).contains(number) else { continue }
            let before = Array(words[..<index].suffix(3))
            let named = before.last == "review" || before.suffix(2) == ["lead", "s"]
                || (before.count == 3 && before[0] == "review" && before[1] == "of" && Int(before[2]) != nil)
            if named || ["of", "review"].contains(words.dropFirst(index + 2).first) { return number }
        }
        return nil
    }

    // MARK: - CI triage

    /// A failed run Nirux triaged (CITriageStore).
    struct TriagedRun: Equatable, Sendable {
        let id: String
        let pullRequest: Int?
        let verdict: String
        let reason: String?
        let tests: [String]
        let triagedAt: TimeInterval
    }

    /// The runs of these repositories (`owner/name`) Nirux triaged in the
    /// window, and the tests it learned are flaky then.
    static func ciFacts(_ store: CITriageStore, repositories: [String], window: Window) -> (runs: [TriagedRun], flakyTests: [String]) {
        let names = repositories.map { "/" + $0.lowercased() }
        let kept = store.repositories.filter { key, _ in names.contains { key.hasSuffix($0) } }.values
        let runs = kept.flatMap { repository in
            repository.runs.filter { window.contains($0.value.triagedAt) }.map { id, record in
                TriagedRun(
                    id: id, pullRequest: record.pullRequest, verdict: record.verdict, reason: record.reason,
                    tests: record.tests, triagedAt: record.triagedAt
                )
            }
        }
        let flaky = kept.flatMap { $0.flakyTests.filter { window.contains($0.value) }.keys }
        return (runs.sorted { $0.triagedAt < $1.triagedAt }, Array(Set(flaky)).sorted())
    }

    // MARK: - Missions

    struct MissionFact: Equatable, Sendable {
        enum Kind: String, Sendable {
            case held
            case givenUp = "given up"
            case withdrawn
            case crossed
            case handedToUser = "handed to the user"
            case answeredByUser = "answered by the user"
        }

        let kind: Kind
        /// "tell to feat/x", "question from feat/x"…: the Mission's branch
        /// (or title).
        let message: String
        let sentAt: TimeInterval
        /// When what put it in the window happened (typed, given up,
        /// answered…): a read that leaves it out ends there.
        var at: TimeInterval
        /// What happened to it, after its sending time.
        let detail: String
        let excerpt: String
        /// The answer, for a question the user answered or that was
        /// handed to them.
        var answer: String?
        /// The user wrote `answer` in Nirux, rather than the parent.
        var answeredByUser = false
    }

    /// The messages of `missions` that went wrong in the window: held
    /// (typed `heldAfter` or more after they were sent, or still waiting),
    /// given up, withdrawn, crossed (typed once the other side had moved on); and the
    /// questions handed to the user or answered by them. Lines that look
    /// like a secret are withheld.
    static func missionFacts(_ missions: [Mission], window: Window, timeZone: TimeZone = .current) -> [MissionFact] {
        missions.flatMap { mission in
            mission.events.flatMap { event -> [MissionFact] in
                let reading = EventReading(mission: mission, event: event, window: window, timeZone: timeZone)
                switch event.kind {
                case .instruction: return [reading.instructionFact()].compactMap { $0 }
                case .question, .completed: return reading.childMessageFacts()
                case .response: return [reading.crossedAnswerFact()].compactMap { $0 }
                case .acknowledged, .didNotStart: return []
                }
            }
        }.sorted { $0.sentAt < $1.sentAt }
    }

    /// One event of a Mission, read for the daily pass.
    private struct EventReading {
        let mission: Mission
        let event: MissionEvent
        let window: Window
        let timeZone: TimeZone

        private func fact(
            _ kind: MissionFact.Kind, _ message: String, _ detail: String, at: TimeInterval, answer: MissionEvent? = nil
        ) -> MissionFact {
            var fact = MissionFact(kind: kind, message: message, sentAt: event.timestamp, at: at, detail: detail, excerpt: quote(event.message))
            fact.answer = answer.map { quote($0.message, maxLength: maxAnswerLength) }
            fact.answeredByUser = answer?.answeredByUser == true
            return fact
        }

        private func clockAt(_ time: TimeInterval) -> String {
            clock(time, timeZone: timeZone)
        }

        /// A tell given up, withdrawn, crossed (typed after the task's result), held,
        /// or still waiting.
        func instructionFact() -> MissionFact? {
            let message = "tell to \(mission.branch)"
            if let expired = event.expiredAt {
                // Its time ran out, or it went in only partly.
                guard window.contains(expired) else { return nil }
                if event.withdrawn == true {
                    return fact(.withdrawn, message, "taken back untyped after \(duration(expired - event.timestamp))", at: expired)
                }
                return fact(.givenUp, message, "given up after \(duration(expired - event.timestamp))", at: expired)
            }
            guard let typed = event.childConsumedAt else {
                let waited = window.end - event.timestamp
                guard window.contains(event.timestamp), waited >= heldAfter else { return nil }
                return fact(.held, message, "still untyped after \(duration(waited))", at: event.timestamp)
            }
            guard window.contains(typed) else { return nil }
            let result = mission.events.first { $0.kind == .completed && $0.timestamp > event.timestamp && $0.timestamp < typed }
            if let result {
                return fact(.crossed, message, "typed at \(clockAt(typed)), after its result (\(clockAt(result.timestamp)))", at: typed)
            }
            guard typed - event.timestamp >= heldAfter else { return nil }
            return fact(.held, message, "typed \(duration(typed - event.timestamp)) later", at: typed)
        }

        /// A question or a result held on its way to the parent; a question
        /// the user answered.
        func childMessageFacts() -> [MissionFact] {
            let message = (event.kind == .question ? "question from " : "result from ") + mission.branch
            let answer = mission.events.first { $0.kind == .response && $0.inReplyTo == event.id }
            var facts: [MissionFact] = []
            if let typed = event.parentTypedAt {
                if window.contains(typed), typed - event.timestamp >= heldAfter {
                    facts.append(fact(.held, message, "typed into its parent \(duration(typed - event.timestamp)) later", at: typed))
                }
            } else if event.handedToUserBecause == nil {
                // Never typed into the Lead: Nirux types one for an hour only.
                // Another parent may have read it with `receive`.
                if let answer, answer.answeredByUser != true, mission.reportsToLead == true {
                    if window.contains(answer.timestamp), answer.timestamp - event.timestamp >= heldAfter {
                        let waited = duration(answer.timestamp - event.timestamp)
                        facts.append(fact(.held, message, "answered \(waited) later, never typed into its parent", at: answer.timestamp))
                    }
                } else if answer == nil, event.parentConsumedAt == nil, window.contains(event.timestamp),
                          window.end - event.timestamp >= heldAfter {
                    let waited = duration(window.end - event.timestamp)
                    facts.append(fact(.held, message, "not typed into its parent after \(waited)", at: event.timestamp))
                }
            }
            guard event.kind == .question else { return facts }
            // Handed over (answered or not) in the window: by when it was.
            let handed = answer?.timestamp ?? event.handedToUserAt ?? event.timestamp
            if let reason = event.handedToUserBecause, window.contains(handed) {
                facts.append(fact(.handedToUser, message, "why: \(quote(reason))", at: handed, answer: answer))
            } else if let answer, answer.answeredByUser == true, window.contains(answer.timestamp) {
                facts.append(fact(.answeredByUser, message, "the user answered it in Nirux", at: answer.timestamp, answer: answer))
            }
            return facts
        }

        /// An answer typed into the task after it had asked a newer question.
        func crossedAnswerFact() -> MissionFact? {
            guard let typed = event.childConsumedAt, window.contains(typed),
                  let question = mission.events.first(where: { $0.id == event.inReplyTo }),
                  let newer = mission.events.first(where: { other in
                      other.kind == .question && other.timestamp > question.timestamp && other.timestamp < typed
                  })
            else { return nil }
            let detail = "typed at \(clockAt(typed)), after its newer question (\(clockAt(newer.timestamp)))"
            return fact(.crossed, "answer to \(mission.branch)", detail, at: typed)
        }
    }

    // MARK: - The digest

    struct Facts: Sendable {
        var spaceName: String
        var window: Window
        /// The space's recorded reviews of the last 30 days.
        var findings: [ReviewFindings.Entry]
        var repositories: [RepositoryReport]
        var triagedRuns: [TriagedRun]
        var flakyTests: [String]
        var waitWindow: Window?
        var threadWaits: [ThreadWaits] = []
        var missions: [MissionFact]
        /// RuleProposalStore's: pending, and decided in the last 90 days.
        var proposals: [RuleProposal]
        /// The brief's "Rules learned", as sessions read them now.
        var briefRules: [String]
        /// The space's open tasks, as they stand at the window's end.
        var tasks: [TaskActivity] = []
        /// The forgotten tasks the last read listed (`ForgottenTask.key`).
        var reported: Set<String> = []
        /// The review starts in the window the checklist reached
        /// (`ReviewChecklist.reached`).
        var checklistReach = ReviewChecklist.Tally()
        var planLines: [String] = []
        /// What agents flagged in their environment (`flag_knowledge`), as kept.
        var environmentFlags: [KnowledgeFlag] = []

        /// Anything for the pass to read. What GitHub didn't say isn't: a
        /// signed-out gh would make every day one.
        var hasNews: Bool {
            findings.contains { !$0.findings.isEmpty && window.contains($0.time) }
                || repositories.contains { !$0.merged.isEmpty || !$0.reruns.isEmpty }
                || !triagedRuns.isEmpty || !flakyTests.isEmpty || !missions.isEmpty || !threadWaits.isEmpty
                || proposals.contains { window.contains($0.decidedAt) }
                || forgottenTasks(tasks, now: window.end).contains { !reported.contains($0.key) }
                || checklistReach.isBroken
                || flagsSomethingNew
        }

        /// The window holds an environment flag about something not flagged
        /// in the week before it: what stays broken isn't news twice, what
        /// comes back later is.
        private var flagsSomethingNew: Bool {
            let week = (window.start - 7 * 86_400)..<window.start
            let before = Set(environmentFlags.filter { week.contains($0.time) }.map { ProjectMemory.folded($0.about) })
            return environmentFlags.contains { window.contains($0.time) && !before.contains(ProjectMemory.folded($0.about)) }
        }

        /// The pass runs on news, or on anything waiting: its morning line
        /// says so, and the quiet text keeps it from proposing rules.
        var needsPass: Bool {
            let waits = waits
            return hasNews || !planLines.isEmpty || !(waits.onUser + waits.onLead + waits.redCI).isEmpty
        }

        /// The open tasks waiting on the user, on the Lead, and on their red CI.
        var waits: (onUser: [String], onLead: [String], redCI: [String]) {
            let open = tasks.filter { !$0.mergedLately }
            return (
                open.filter { $0.waitsOnUser != nil || $0.question.map { $0.handedToUser && !$0.isDismissed } ?? false }.map(\.title),
                open.filter { $0.question.map { !$0.handedToUser || $0.isDismissed } ?? false }.map(\.title),
                open.filter { $0.pullRequest?.state == .open && $0.pullRequest?.ciStatus == "FAILURE" }
                    .map { "\($0.title) (#\($0.pullRequest?.number ?? 0))" }
            )
        }

        /// GitHub may answer next time: the window isn't marked read.
        var readsAgain: Bool { repositories.contains(where: \.readsAgain) }

        /// The Lead row's counts, read at `time`.
        func note(at time: TimeInterval) -> Note {
            let flaky = Set(flakyTests).union(triagedRuns.filter { $0.verdict == "flaky" }.flatMap(\.tests))
            let messages = missions.filter { [.held, .givenUp].contains($0.kind) }.count
            return Note(at: time, pullRequests: repositories.map(\.merged.count).reduce(0, +), flakyTests: flaky.count, messages: messages)
        }
    }

    /// What `daily_pass` answers, and how far it read: up to the first
    /// fact it had to leave out (it says so), else the window's end. The
    /// window is marked read up to there only.
    struct Digest: Equatable, Sendable {
        let text: String
        let readUntil: TimeInterval
        var nextWaitPage: WaitPage?
        /// The forgotten tasks it lists (`ForgottenTask.key`).
        var listed: [String] = []
    }

    /// How much a section lists, lowered until the digest fits
    /// `maxCharacters`.
    private struct Limits {
        let items: Int
        let sightings: Int
    }

    private static let limits = [
        Limits(items: maxItems, sightings: maxSightings), Limits(items: 15, sightings: 3), Limits(items: 8, sightings: 2),
        Limits(items: 4, sightings: 1)
    ]

    /// A section, the times of the facts it left out, and of all the
    /// facts it holds (a section dropped to fit leaves them all out).
    private struct Part {
        var text: String?
        var leftOut: [TimeInterval] = []
        var times: [TimeInterval] = []
        var waitRows = 0
        /// The forgotten tasks it lists.
        var listed: [String] = []
        /// Never left out to fit: the morning line, what to do, what GitHub
        /// didn't say, the rules (decided and dismissed ones vanish otherwise).
        var isKept = false

        func kept() -> Part {
            var part = self
            part.isKept = true
            return part
        }
    }

    static func digest(_ facts: Facts, timeZone: TimeZone = .current, budget: Int = maxCharacters) -> Digest {
        let window = facts.window
        let since = clock(window.start, timeZone: timeZone)
        let header = "# Daily pass · \(facts.spaceName) · since \(since)"
        let forgotten = forgottenTasks(facts.tasks, now: window.end, timeZone: timeZone)
        let planSection = facts.planLines.isEmpty ? nil
            : (["## Day plan"] + facts.planLines + ["Propose to the user what to close or carry forward."]).joined(separator: "\n")
        guard facts.hasNews else {
            let merged = facts.repositories.contains { !$0.problems.isEmpty } ? "" : "no pull request merged, "
            let failure = facts.waits.redCI.isEmpty ? "no CI failure, " : ""
            let tasks = forgottenSection(forgotten, reported: facts.reported, limits[0])
            let quiet = header + "\n\n" + morningSection(facts) + "\n\nNothing happened since \(since): no review recorded, "
                + "\(merged)\(failure)no Mission message held, no rule decided. " + (planSection == nil ? "Nothing to propose" : "No rule to propose")
                + (tasks.text == nil ? ": say so in one line." : ".")
            let sections = [gitHubSection(facts), checklistSection(facts), tasks.text, planSection].compactMap { $0 }
            return Digest(text: ([quiet] + sections).joined(separator: "\n\n"), readUntil: window.end, listed: tasks.listed)
        }
        // The rules before the facts; each section lists its facts in time
        // order, so what it leaves out comes after what it shows.
        var parts: [Part] = []
        for limit in limits {
            parts = [
                Part(text: morningSection(facts)).kept(), Part(text: instructions(facts)).kept(), Part(text: gitHubSection(facts)).kept(),
                Part(text: checklistSection(facts)).kept(), rulesSection(facts, limit).kept(),
                Part(text: planSection),
                forgottenSection(forgotten, reported: facts.reported, limit), findingsSection(facts, limit),
                pullRequestsSection(facts, limit), ciSection(facts, limit, timeZone: timeZone), environmentSection(facts, limit),
                missionsSection(facts, limit, timeZone: timeZone), threadWaitsSection(facts, limit)
            ]
            if joined(header, parts).count <= budget { break }
        }
        // Still too long: the last sections go whole, their facts left out.
        for index in parts.indices.reversed() where !parts[index].isKept && joined(header, parts).count > budget {
            parts[index] = Part(text: nil, leftOut: parts[index].times)
        }
        var text = joined(header, parts)
        if text.count > budget { text = String(text.prefix(budget)) + "\n… (cut at \(budget) characters)" }
        // Always later than the window's start: a read that couldn't move
        // would show the same facts every day.
        let readUntil = parts.flatMap(\.leftOut).filter { $0 > window.start }.min().map { min($0, window.end) } ?? window.end
        if readUntil < window.end {
            text += "\n\nLeft out: what came after \(clock(readUntil, timeZone: timeZone)). The window is read up to there only: "
                + "call daily_pass again for the rest once you have proposed."
        }
        let shown = parts.last?.waitRows ?? 0
        let page = WaitPage(window: facts.waitWindow ?? window)
        let continuation = page.next(afterShowing: shown, of: facts.threadWaits)
        if continuation != nil { text += "\n\n" + WaitPage.more }
        return Digest(text: text, readUntil: readUntil, nextWaitPage: continuation, listed: parts.flatMap(\.listed))
    }

    /// The line the user reads first on coming back: what landed, and what
    /// waits and on whom (the user, the Lead, or the task with its red CI).
    static func morningLine(_ facts: Facts) -> String {
        let landed = facts.repositories.flatMap(\.merged).sorted { $0.mergedAt < $1.mergedAt }.map { "#\($0.number)" }
        let (onUser, onLead, red) = facts.waits
        let waits = [("waiting on you", onUser), ("on the Lead", onLead), ("red CI, on the task", red)]
            .filter { !$0.1.isEmpty }.map { "\($0.0): \(listed($0.1))" }
        let unread = facts.repositories.contains { !$0.problems.isEmpty }
        let what = landed.isEmpty ? (unread ? "nothing GitHub could say" : "nothing") : listed(landed) + (unread ? " (GitHub said part only)" : "")
        return "Overnight: landed \(what)"
            + (waits.isEmpty ? ", nothing waits." : "; " + waits.joined(separator: "; ") + ".")
    }

    private static func morningSection(_ facts: Facts) -> String {
        "## Morning line\nOpen your answer to the user with this line, as it is:\n" + morningLine(facts)
    }

    private static func listed(_ items: [String], max: Int = 4) -> String {
        items.prefix(max).joined(separator: ", ") + (items.count > max ? " and \(items.count - max) more" : "")
    }

    private static func joined(_ header: String, _ parts: [Part]) -> String {
        ([header] + parts.compactMap(\.text)).joined(separator: "\n\n")
    }

    private static func instructions(_ facts: Facts) -> String {
        let pending = facts.proposals.filter(\.isPending).count
        let limit = RuleProposalStore.maxPending
        let free = max(0, limit - pending)
        guard free > 0 else {
            return "Propose no rule now: \(limit) already wait for the user. Tell them in a few lines what you would propose "
                + "once they decide, with its evidence from this digest."
        }
        return """
            Look for the friction a rule in the brief would have prevented, and propose at most \(free) with propose_rule \
            (\(pending) of \(limit) already wait for the user), the strongest first:
            - a finding kind seen in two tasks or more, or kinds that name one class in other words;
            - a pull request that needed three review rounds or more, or whose round commits name a class another one's do;
            - a test flaky twice, a message held, given up or crossed, a question you had to hand to the user, the user's answers.
            A rule is an instruction every later task follows, in one or two lines. A bug in Nirux, a flaky test or what got in \
            agents’ way is a task to start, not a rule. Cite this digest's handles (#PR, run, test, task) in evidence. Drop a \
            candidate the brief's rules or the dismissed ones already say, in other words too. Then tell the user in a few lines \
            what you proposed and what you held back.
            """
    }

    private static func gitHubSection(_ facts: Facts) -> String? {
        let lines = facts.repositories.flatMap { report in report.problems.map { "- \(report.name): \($0)" } }
        guard !lines.isEmpty else { return nil }
        let after = facts.readsAgain
            ? "The next pass reads this window again. Read what you need with gh meanwhile."
            : "Read what you need with gh."
        return section("What GitHub didn’t say", lines + [after], total: lines.count + 1)
    }

    /// The review starts the checklist missed, as counted. Only none in
    /// several sessions asks for a task: Nirux tells a review's fork by a
    /// file Claude Code doesn't document (`ReviewChecklist.forkedSkill`).
    private static func checklistSection(_ facts: Facts) -> String? {
        let tally = facts.checklistReach
        guard tally.reached < tally.started else { return nil }
        let line = tally.isBroken
            ? "- The review checklist reached none of \(tally.started) /code-review starts in this window, in \(tally.sessions) sessions: "
                + "Nirux may no longer tell a review's fork from other subagents. Start a task to find out."
            : "- The review checklist reached \(tally.reached) of \(tally.started) /code-review starts in this window "
                + "(an approximate count: nothing to do)."
        return section("Review checklist", [line], total: 1)
    }

    /// The tasks forgotten at the window's end, those the last read didn't
    /// list first: a snapshot of now, not a fact of the window.
    private static func forgottenSection(_ forgotten: [ForgottenTask], reported: Set<String>, _ limit: Limits) -> Part {
        guard !forgotten.isEmpty else { return Part() }
        let isNew = { (task: ForgottenTask) in !reported.contains(task.key) }
        let shown = (forgotten.filter(isNew) + forgotten.filter { !isNew($0) }).prefix(limit.items)
        var lines = ["Nirux only lists them: nothing was closed or told. Make each move, or tell the user why not."]
        lines += shown.filter(isNew).map(\.line)
        let again = shown.filter { !isNew($0) }.map(\.line)
        if !again.isEmpty { lines += ["Listed last time too, nothing changed since:"] + again }
        let text = section("Tasks you may have forgotten", lines, total: lines.count + forgotten.count - shown.count)
        // Listed last time and left out now for room: still known.
        let shownKeys = Set(shown.map(\.key))
        return Part(text: text, listed: shown.map(\.key) + forgotten.filter { !isNew($0) && !shownKeys.contains($0.key) }.map(\.key))
    }

    /// The kinds seen in the window, with where else they showed up in
    /// the last 30 days.
    private static func findingsSection(_ facts: Facts, _ limit: Limits) -> Part {
        let window = facts.window
        // Each kind by when the window first saw it: the earliest are shown,
        // most seen first; older sightings are context, not facts left out.
        let seen = ReviewFindings.kinds(facts.findings).compactMap { kind in
            kind.sightings.map(\.time).filter { window.contains($0) }.min().map { (kind, $0) }
        }
        guard !seen.isEmpty else { return Part() }
        let byTime = seen.sorted { $0.1 < $1.1 }
        let shownNames = Set(byTime.prefix(limit.items).map(\.0.name))
        let kinds = seen.map(\.0).filter { shownNames.contains($0.name) }
        let lines = kinds.map { kind in
            let tasks = kind.taskCount == 1 ? "1 task" : "\(kind.taskCount) tasks"
            let sightings = kind.sightings.suffix(limit.sightings).map { "\($0.handle) round \($0.round) “\(quote($0.text))”" }
            return "- \(kind.name) · \(tasks): " + sightings.joined(separator: "; ")
        }
        return Part(
            text: section("Review findings by kind (record_review, last 30 days)", lines, total: seen.count),
            leftOut: byTime.dropFirst(limit.items).map(\.1), times: byTime.map(\.1)
        )
    }

    private static func pullRequestsSection(_ facts: Facts, _ limit: Limits) -> Part {
        var leftOut: [TimeInterval] = []
        let parts = facts.repositories.compactMap { report -> String? in
            guard !report.merged.isEmpty else { return nil }
            // A task's reviews recorded in this repository, by branch:
            // those before its pull request opened count.
            // One recorded before reviews kept their repository: any.
            let recorded = facts.findings.filter { $0.repository.map(report.folders.contains) ?? true }
            let recordedRounds = Dictionary(recorded.map { ($0.task, $0.round) }, uniquingKeysWith: max)
            leftOut += report.merged.dropFirst(limit.items).map(\.mergedAt)
            let lines = report.merged.prefix(limit.items).map { pull in
                let rounds = max(pull.rounds, recordedRounds[pull.branch] ?? 0)
                let reruns = report.reruns.filter { $0.branch == pull.branch }.count
                var line = "- #\(pull.number) “\(pull.title)” · branch \(pull.branch)"
                line += rounds == 1 ? " · 1 review round" : " · \(rounds) review rounds"
                if reruns > 0 { line += reruns == 1 ? " · 1 run rerun" : " · \(reruns) runs rerun" }
                if let why = pull.why { line += "\n  Why: \(why)" }
                if !pull.roundCommits.isEmpty {
                    line += "\n  Round commits: " + pull.roundCommits.prefix(limit.sightings).map { "“\(quote($0))”" }.joined(separator: "; ")
                }
                return line
            }
            return section("Pull requests merged in \(report.name)", lines, total: report.merged.count)
        }
        let times = facts.repositories.flatMap { $0.merged.map(\.mergedAt) }
        return Part(text: parts.isEmpty ? nil : parts.joined(separator: "\n\n"), leftOut: leftOut, times: times)
    }

    /// The tests learned flaky, all on one line, outside the cut (their
    /// time isn't kept); then the runs, by time.
    private static func ciSection(_ facts: Facts, _ limit: Limits, timeZone: TimeZone) -> Part {
        var items: [(time: TimeInterval, line: String)] = facts.triagedRuns.map { run in
            var line = "- run \(run.id)" + (run.pullRequest.map { " (#\($0))" } ?? "") + ": \(run.verdict)"
            if let reason = run.reason { line += ", \(quote(reason))" }
            if !run.tests.isEmpty { line += " · failed: " + run.tests.prefix(limit.sightings).joined(separator: ", ") }
            return (run.triagedAt, line + " · triaged \(clock(run.triagedAt, timeZone: timeZone))")
        }
        for report in facts.repositories {
            let merged = Dictionary(report.merged.map { ($0.branch, $0.number) }, uniquingKeysWith: { first, _ in first })
            items += report.reruns.map { rerun in
                (rerun.startedAt, "- rerun: run \(rerun.id) · \(rerun.workflow) · branch \(rerun.branch)"
                    + (merged[rerun.branch].map { " (#\($0))" } ?? "") + " · attempt \(rerun.attempt), \(rerun.conclusion)")
            }
        }
        items.sort { $0.time < $1.time }
        let flaky = facts.flakyTests.isEmpty ? [] : ["- learned flaky (failed, then passed on a rerun of the same commit): "
            + facts.flakyTests.joined(separator: ", ")]
        guard !items.isEmpty || !flaky.isEmpty else { return Part() }
        return Part(
            text: section("CI", flaky + items.prefix(limit.items).map(\.line), total: flaky.count + items.count),
            leftOut: items.dropFirst(limit.items).map(\.time), times: items.map(\.time)
        )
    }

    /// What agents flagged in their environment in the window, by time,
    /// then what the last ones before it were about: what comes back shows.
    private static func environmentSection(_ facts: Facts, _ limit: Limits) -> Part {
        let flags = facts.environmentFlags.sorted { $0.time < $1.time }
        let shown = flags.filter { facts.window.contains($0.time) }
        guard !shown.isEmpty else { return Part() }
        let what = "Agents flagged these with flag_knowledge and went on; the quoted words are theirs. What comes back is a task to "
            + "start, or a line to the user when the fix is theirs (a sign-in, a tool to install, the setup script)."
        let lines = shown.prefix(limit.items).map { flag -> String in
            let task = facts.tasks.first { $0.id == flag.task }.map { "“\(quote($0.title))” " } ?? ""
            return "- \(task)flagged “\(quote(flag.about)): \(quote(flag.text))" + (flag.evidence.map { " · \(quote($0))" } ?? "") + "”"
        }
        let earlier = flags.reversed().filter { $0.time < facts.window.start }.map(\.about)
            .reduce(into: [String]()) { kept, about in
                if !kept.contains(where: { ProjectMemory.folded($0) == ProjectMemory.folded(about) }) { kept.append(about) }
            }
            .prefix(limit.sightings).map { "“\(quote($0))”" }
        let before = earlier.isEmpty ? [] : ["- flagged before this window: " + earlier.joined(separator: "; ")]
        return Part(
            text: ([section("What got in agents’ way", [what] + lines, total: 1 + shown.count)] + before).joined(separator: "\n"),
            leftOut: shown.dropFirst(limit.items).map(\.time), times: shown.map(\.time)
        )
    }

    private static func threadWaitsSection(_ facts: Facts, _ limit: Limits) -> Part {
        let waits = WaitPage(window: facts.waitWindow ?? facts.window).remaining(in: facts.threadWaits)
        guard !waits.isEmpty else { return Part() }
        let shown = waits.prefix(limit.items)
        return Part(text: section("Task waits in this window", shown.map(\.line), total: waits.count), waitRows: shown.count)
    }

    private static func missionsSection(_ facts: Facts, _ limit: Limits, timeZone: TimeZone) -> Part {
        guard !facts.missions.isEmpty else { return Part() }
        let missions = facts.missions.sorted { $0.at < $1.at }
        let lines = missions.prefix(limit.items).map { fact in
            let sent = clock(fact.sentAt, timeZone: timeZone)
            var line = "- \(fact.kind.rawValue) · \(fact.message), sent \(sent), \(fact.detail): “\(fact.excerpt)”"
            if fact.kind == .handedToUser || fact.kind == .answeredByUser {
                let who = fact.answeredByUser ? "The user answered" : "Answered"
                line += fact.answer.map { "\n  \(who): “\($0)”" } ?? "\n  Not answered yet."
            }
            return line
        }
        return Part(
            text: section("Mission messages", lines, total: missions.count), leftOut: missions.dropFirst(limit.items).map(\.at),
            times: missions.map(\.at)
        )
    }

    private static func rulesSection(_ facts: Facts, _ limit: Limits) -> Part {
        var parts: [String] = []
        let decided = facts.proposals.filter { facts.window.contains($0.decidedAt) }.sorted { ($0.decidedAt ?? 0) < ($1.decidedAt ?? 0) }
        if !decided.isEmpty {
            parts.append(section("Rules the user decided since then", decided.prefix(limit.items).map { proposal in
                if proposal.wasInBrief == true { return "- already in the brief: “\(proposal.addedRule ?? proposal.rule)”" }
                if proposal.addedAt != nil { return "- added: “\(proposal.addedRule ?? proposal.rule)”" }
                return "- dismissed: “\(proposal.rule)”"
            }, total: decided.count))
        }
        let pending = facts.proposals.filter(\.isPending)
        if !pending.isEmpty {
            parts.append(section("Rules waiting for the user", pending.map { "- “\($0.rule)” (\($0.evidence))" }, total: pending.count))
        }
        if !facts.briefRules.isEmpty {
            let lines = facts.briefRules.prefix(limit.items * 2).map { "- \($0)" }
            parts.append(section("The brief's rules learned", lines, total: facts.briefRules.count))
        }
        let since = facts.window.end - RuleProposalStore.dismissedLifetime
        let dismissed = facts.proposals.filter { ($0.dismissedAt ?? -.infinity) >= since }
        if !dismissed.isEmpty {
            let lines = dismissed.prefix(limit.items).map { "- “\($0.rule)”" }
            parts.append(section("Rules dismissed in the last 90 days", lines, total: dismissed.count))
        }
        return Part(text: parts.isEmpty ? nil : parts.joined(separator: "\n\n"), leftOut: decided.dropFirst(limit.items).compactMap(\.decidedAt))
    }

    /// A heading and its lines, saying how many were left out.
    private static func section(_ title: String, _ lines: [String], total: Int) -> String {
        let more = total > lines.count ? ["- … and \(total - lines.count) more"] : []
        return (["## \(title)"] + lines + more).joined(separator: "\n")
    }

    // MARK: - The schedule

    /// The hour a pass is due after, local time, unless the space says.
    static let defaultHour = 6
    /// The Lead's last hook event at least this long ago: it isn't working.
    static let leadIdle: TimeInterval = 30 * 60
    /// The user away from Nirux at least this long: the pass won't hold
    /// up what they came back to ask the Lead.
    static let userAway: TimeInterval = 10 * 60
    /// How long the Lead row shows a pass's note.
    static let noteLifetime: TimeInterval = 24 * 3600

    /// No pass this soon after the last: an hour moved later, or a pass the
    /// user asked for just before the hour, doesn't bring a second.
    static let minimumGap: TimeInterval = 12 * 3600

    /// When `hour` last struck at or before `now`, local time (on a day
    /// the clock skips it, the time it jumps to).
    static func lastStroke(of hour: Int, before now: TimeInterval, timeZone: TimeZone = .current) -> TimeInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = Date(timeIntervalSince1970: now)
        let stroke = { (day: Date) in calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) }
        guard let today = stroke(date) else { return now - 86_400 }
        if today <= date { return today.timeIntervalSince1970 }
        return calendar.date(byAdding: .day, value: -1, to: date).flatMap(stroke)?.timeIntervalSince1970 ?? now - 86_400
    }

    /// Due once `hour` struck since the last pass read (when, not up to
    /// where: a read cut short ends its window earlier), was typed, or
    /// found nothing to read, and `minimumGap` after it.
    static func isDue(_ state: DailyPassState, hour: Int, now: TimeInterval, timeZone: TimeZone = .current) -> Bool {
        let stroke = lastStroke(of: hour, before: now, timeZone: timeZone)
        let last = [state.readAt ?? state.end, state.typedAt, state.checkedAt].compactMap { $0 }.max() ?? -.infinity
        return last < stroke && now - last >= minimumGap
    }

    /// Never while the Lead works, waits on the user, or the user is around:
    /// its prompt free with no question for the user, its last hook event
    /// `leadIdle` ago, nothing waiting to be typed into it, the user away
    /// `userAway` (since the Mac woke, at least).
    static func isQuiet(
        promptFree: Bool, lastHookAt: TimeInterval, messageWaiting: Bool, awaySince: TimeInterval?, now: TimeInterval
    ) -> Bool {
        promptFree && now - lastHookAt >= leadIdle && !messageWaiting && (awaySince.map { now - $0 >= userAway } ?? false)
    }

    /// How long a check waits after GitHub didn't answer, or the pass
    /// couldn't be recorded.
    static let retryAfter: TimeInterval = 15 * 60

    /// What Nirux types into the Lead's prompt when a pass is due.
    static var prompt: String {
        "\(MissionPromptText.prefix) Daily pass: call daily_pass, then propose what would have prevented the day’s friction, "
            + "as its text says."
    }

    /// The Lead row's line for a day after a pass.
    struct Note: Codable, Equatable, Sendable {
        var at: TimeInterval
        var pullRequests: Int
        var flakyTests: Int
        /// Held or given up.
        var messages: Int
    }

    /// A pass's turn rarely runs longer: the rules proposed then are its.
    static let passTurn: TimeInterval = 3600

    /// The rules proposed in the pass a note is of.
    static func rulesProposed(_ proposals: [RuleProposal], in note: Note) -> Int {
        proposals.filter { $0.proposedAt >= note.at && $0.proposedAt < note.at + passTurn }.count
    }

    /// "6 PRs, 1 flaky test, 2 rules proposed".
    static func noteCounts(_ note: Note, rulesProposed: Int) -> String {
        func counted(_ count: Int, _ one: String, _ many: String) -> String? {
            count == 0 ? nil : "\(count) \(count == 1 ? one : many)"
        }
        return [
            counted(note.pullRequests, "PR", "PRs"), counted(note.flakyTests, "flaky test", "flaky tests"),
            counted(note.messages, "message held or lost", "messages held or lost"),
            counted(rulesProposed, "rule proposed", "rules proposed") ?? "no rule proposed"
        ].compactMap { $0 }.joined(separator: ", ")
    }

    // MARK: - Text

    /// `text` on one line, its lines that look like a secret withheld.
    static func quote(_ text: String, maxLength: Int = maxQuoteLength) -> String {
        let shown = TranscriptLastMessage.withholdingSecrets(text).text
        return AgentText.clean(MissionPromptText.quoted(shown), maxLength: maxLength) ?? ""
    }

    /// `11-19 06:12`.
    static func clock(_ time: TimeInterval, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: Date(timeIntervalSince1970: time))
        return String(format: "%02d-%02d %02d:%02d", parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)
    }

    /// `45 min`, `2 h 40 min`, `3 d 4 h`.
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(0, Int(seconds / 60))
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 24 * 60 { return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min" }
        let hours = minutes / 60
        return hours % 24 == 0 ? "\(hours / 24) d" : "\(hours / 24) d \(hours % 24) h"
    }

    static func isoTime(_ time: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: time))
    }

    static func time(fromISO text: String) -> TimeInterval? {
        ISO8601DateFormatter().date(from: text)?.timeIntervalSince1970
    }
}

/// When a space's last daily pass read, so the next one starts there:
/// `daily-pass.json` beside its brief, 0600. A file that can't be read
/// counts as none: the next pass reads the last day.
struct DailyPassState: Codable, Equatable, Sendable {
    static let fileName = "daily-pass.json"
    /// A call this soon after the last one reads its window again, longer:
    /// the Lead asking again (after a compaction, or a call that timed out)
    /// sees the same facts.
    static let extendWithin: TimeInterval = 2 * 3600
    static let firstWindow: TimeInterval = 24 * 3600
    static let longestWindow: TimeInterval = 7 * 24 * 3600

    var start: TimeInterval?
    var end: TimeInterval?
    /// When the Lead last read its day: past `end` after a read cut short.
    var readAt: TimeInterval?
    /// When Nirux last typed the daily line into the Lead.
    var typedAt: TimeInterval?
    /// The forgotten tasks the last read listed (`ForgottenTask.key`): no
    /// news until their kind or last activity changes.
    var listedTasks: [String]?
    /// When a due pass last found nothing to read.
    var checkedAt: TimeInterval?
    /// The last pass's counts, for the Lead row.
    var note: DailyPass.Note?
    var nextWaitPage: DailyPass.WaitPage?
    var waitsThrough: TimeInterval?

    func waitWindow(for window: DailyPass.Window) -> DailyPass.Window {
        guard let waitsThrough else { return window }
        return DailyPass.Window(start: max(window.start, waitsThrough), end: window.end)
    }

    /// The window a call at `now` reads, and the state to save once it
    /// was read; nil for a call that reads the last window again, so calls
    /// in a row don't keep stretching it. Only after a read that showed
    /// all (its note's time is its end): not after a read cut short, a
    /// quiet check, or the daily line typed since, whose next call is a
    /// new pass. `extending` false reads from the last read only (the
    /// daily check's news).
    func reading(now: TimeInterval, extending: Bool = true) -> (window: DailyPass.Window, next: DailyPassState?) {
        // Not over a window a quiet check marked read either.
        if extending, let start, let end, now - end < Self.extendWithin, (typedAt ?? -.infinity) <= end,
           (checkedAt ?? -.infinity) < end, note?.at == end {
            return (DailyPass.Window(start: max(start, now - Self.longestWindow), end: now), nil)
        }
        let window = DailyPass.Window(start: max(end ?? now - Self.firstWindow, now - Self.longestWindow), end: now)
        var next = self
        (next.start, next.end) = (window.start, window.end)
        return (window, next)
    }

    /// Once a call read `reading(now:)`'s window: marked read up to
    /// `readUntil` (the digest's first fact left out), unless GitHub may
    /// answer next time; with its note, which keeps the time of the pass a
    /// second read reads again: the rules proposed since count.
    func afterReading(_ next: DailyPassState?, readsAgain: Bool, note: DailyPass.Note, readUntil: TimeInterval) -> DailyPassState {
        var state = self
        if let next, let end = next.end, !readsAgain { (state.start, state.end) = (next.start, min(end, readUntil)) }
        state.readAt = note.at
        state.note = note
        if next == nil, let earlier = self.note { state.note?.at = earlier.at }
        return state
    }

    static func url(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> URL? {
        SpaceBrief.directory(spaceID: spaceID, stateDirectory: stateDirectory)?.appendingPathComponent(fileName)
    }

    static func load(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) -> DailyPassState {
        guard let url = url(spaceID: spaceID, stateDirectory: stateDirectory),
              case .data(let data) = RegularFileRead.read(url, maxBytes: 64 * 1024)
        else { return DailyPassState() }
        return (try? JSONDecoder().decode(DailyPassState.self, from: data)) ?? DailyPassState()
    }

    func save(spaceID: String, stateDirectory: URL = Persistence.stateDirectory) throws {
        guard let url = Self.url(spaceID: spaceID, stateDirectory: stateDirectory) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try PrivateFileWrite.write(try encoder.encode(self), to: url)
    }
}
