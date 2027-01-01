import Foundation

extension ProductTask {
    /// What Nirux reads around a task when it looks. Nobody types any of it, and the journal keeps the pull requests alone.
    public struct Evidence: Equatable, Sendable {
        public struct Session: Equatable, Sendable {
            public enum State: Equatable, Sendable {
                case working, idle
                case needsUser(question: String)
                case failed(String)
            }

            public let title: String
            public let state: State
            /// When its state began, where the app knows.
            public let since: Date?

            public init(title: String, state: State, since: Date? = nil) {
                self.title = title
                self.state = state
                self.since = since
            }
        }

        public struct PullRequest: Equatable, Sendable {
            public enum State: Equatable, Sendable {
                /// Open, and none of the next four: a draft, one a review holds.
                case open
                case checksRunning, readyToMerge, conflicts
                case checksFailed(String)
                case merged, carried, closed

                var isMerged: Bool { self == .merged || self == .carried }

                var standing: ProductTask.PullRequest.Standing {
                    switch self {
                    case .merged: .merged
                    case .carried: .carried
                    case .closed: .closed
                    default: .open
                    }
                }
            }

            public let number: Int
            public let url: String
            public let state: State
            public let mergedAt: Date?

            public var sources: Set<String> = []
            public let head: String?
            public let tests: [TestRun]?
            public var checkedAt: Date?
            public let build: Int?

            public init(number: Int, url: String, state: State, mergedAt: Date? = nil,
                        head: String? = nil, tests: [TestRun]? = nil, build: Int? = nil) {
                self.head = head
                self.tests = tests
                self.build = build
                self.number = number
                self.url = url
                self.state = state
                self.mergedAt = mergedAt
            }
        }

        /// The task's sessions that are open, in its order.
        public let sessions: [Session]
        public let pullRequests: [PullRequest]
        /// Its line is in the day plan, unchecked.
        public let isPlanned: Bool
        /// The reference of the first task it waits for.
        public let awaited: String?

        public init(sessions: [Session] = [], pullRequests: [PullRequest] = [], isPlanned: Bool = false, awaited: String? = nil) {
            self.sessions = sessions
            self.pullRequests = pullRequests
            self.isPlanned = isPlanned
            self.awaited = awaited
        }
    }

    public struct Reading: Equatable, Sendable {
        public enum State: CaseIterable, Sendable {
            case dropped, delivered, needsUser, failed, working, yours, waiting, ready, unattended
        }

        public let state: State
        /// For a row.
        public let word: String
        /// For the sheet.
        public let phrase: String
        public let since: Date?

        init(_ state: State, _ word: String, _ phrase: String, since: Date? = nil) {
            self.state = state
            self.word = word
            self.phrase = phrase
            self.since = since
        }
    }

    /// How the task reads with `evidence`. One ladder: the first rung that fits gives the state, its words and its
    /// clock, so they can't disagree. What stops an agent comes first, then what failed, then work in progress; what
    /// is the user's comes before what only waits.
    public func reading(_ evidence: Evidence) -> Reading {
        if isDropped { return Reading(.dropped, "Dropped", "Dropped", since: course.last?.when) }
        if let delivery { return delivered(delivery) }
        for session in evidence.sessions {
            guard case .needsUser(let question) = session.state else { continue }
            return Reading(.needsUser, "Decision", question.isEmpty ? "\(session.title) needs you" : question, since: session.since)
        }
        for session in evidence.sessions {
            guard case .failed(let failure) = session.state else { continue }
            return Reading(.failed, "Failed", "\(session.title) · \(failure)", since: session.since)
        }
        let open = evidence.pullRequests.filter { read in pullRequests.contains { $0.url == read.url && $0.standing == .open } }
        for read in open {
            switch read.state {
            case .conflicts: return Reading(.failed, "Conflicts", "#\(read.number) conflicts with its base")
            case .checksFailed(let check): return Reading(.failed, "Checks failed", "\(check) failed on #\(read.number)")
            default: continue
            }
        }
        let active = pullRequests.filter { $0.standing != .closed }
        for pull in active {
            if let failed = pull.tests.first(where: { $0.result == .failed }) {
                return Reading(.failed, "Fix CI", "\(failed.name) failed on #\(pull.number) · \(pull.head?.prefix(8) ?? "")")
            }
        }
        let working = evidence.sessions.filter { $0.state == .working }
        if let first = working.first {
            let phrase = working.count > 1 ? "\(working.count) sessions are working" : "\(first.title) is working"
            return Reading(.working, "Working", phrase, since: working.compactMap(\.since).min())
        }
        if !isEngaged { return Reading(.yours, "To take", "The Lead proposes this brief") }
        if let check, !check.passed { return Reading(.failed, "Retry", "Its last check failed", since: check.date) }
        for result in [TestRun.Result.pending, .cancelled, .skipped, .neutral] {
            if let pull = active.first(where: { pull in
                (!pull.isMerged || result.blocksAfterMerge) && pull.tests.contains { $0.result == result }
            }) {
                let action = result == .pending ? "CI pending" : "CI \(result.rawValue)"
                return Reading(.waiting, action, "#\(pull.number) · \(action) · \(pull.head?.prefix(8) ?? "")")
            }
        }
        if let waiting = pullRequests.first(where: { $0.standing == .open }) {
            let (word, phrase) = switch open.first(where: { $0.url == waiting.url })?.state {
            case .checksRunning: ("Checks", "Checks run on #\(waiting.number)")
            case .readyToMerge: ("To merge", "#\(waiting.number) is ready to merge")
            case _ where !waiting.tests.isEmpty && waiting.tests.allSatisfy({ $0.result == .passed }):
                ("Review PR", "#\(waiting.number) · CI passed on \(waiting.head?.prefix(8) ?? "")")
            default: ("PR open", "#\(waiting.number) is open")
            }
            return Reading(.waiting, word, phrase, since: waiting.firstSeen)
        }
        if let awaited = evidence.awaited { return Reading(.waiting, "After \(awaited)", "Waits for \(awaited)") }
        if isProven { return Reading(.yours, "Verified", "Verified: confirm its delivery", since: check?.date) }
        if check?.passed ?? isMerged {
            guard !brief.criteria.isEmpty else { return Reading(.yours, "Merged", "Merged: say what proves it works", since: lastMerge) }
            guard brief.criteria.allSatisfy({ $0.means == .attestation || holds($0) }) else {
                return isMerged
                    ? Reading(.waiting, "Nightly", "Merged: no nightly carries it yet", since: lastMerge)
                    : Reading(.waiting, "Verified", "Verified: its code isn’t merged yet", since: check?.date)
            }
            return Reading(.yours, "To verify", isAskedAgain ? "Merged since your check: verify it again" : "Merged: verify it", since: lastMerge)
        }
        if evidence.isPlanned { return Reading(.ready, "Today", "In the day plan") }
        if sessions.isEmpty { return Reading(.ready, "", "Not started") }
        return Reading(.unattended, "Idle", evidence.sessions.isEmpty ? "No session is open" : "Nobody works on it", since: course.last?.when)
    }

    private var isAskedAgain: Bool {
        events.contains { event in
            guard case .again(let criterion) = event.change else { return false }
            return attestations.contains { $0.text == criterion && verdict(on: $0) == nil }
        }
    }

    private func delivered(_ delivery: ProductRegister.Delivery) -> Reading {
        let later = pullRequests.first { ($0.standing == .open ? $0.firstSeen : $0.mergedAt ?? .distantPast) > delivery.date }
        let phrase = [delivery.version, later.map { "#\($0.number) came after" }].compactMap { $0 }.joined(separator: " · ")
        return Reading(.delivered, "Delivered", phrase, since: delivery.date)
    }
}
