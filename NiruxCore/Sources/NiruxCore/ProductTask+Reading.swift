import Foundation

extension ProductTask {
    /// What Nirux reads around a task when it looks: its sessions, their pull requests, its place in the plan. Nobody
    /// types any of it. A session it names neither open nor closed is unknown, and nothing is concluded: the app
    /// names closed each of the task's sessions that is open no more.
    public struct Evidence: Hashable, Sendable {
        public struct Session: Hashable, Sendable {
            public enum State: Hashable, Sendable {
                case working, idle
                case needsUser(question: String)
                case failed(String)
            }

            public var workspaceID: String
            public var title: String
            public var state: State
            public var since: TimeInterval
            /// Its pull request's URL.
            public var pullRequest: String?
            /// It sent its result: with no pull request, that ends it.
            public var hasReported: Bool

            public init(
                workspaceID: String, title: String, state: State, since: TimeInterval, pullRequest: String? = nil, hasReported: Bool = false
            ) {
                self.workspaceID = workspaceID
                self.title = title
                self.state = state
                self.since = since
                self.pullRequest = pullRequest
                self.hasReported = hasReported
            }
        }

        public struct PullRequest: Hashable, Sendable {
            public enum State: Hashable, Sendable {
                case checksRunning, readyToMerge, inMergeTrain, conflicts
                case checksFailed(String)
                case merged, carried, closed

                var standing: ProductTask.PullRequest.Standing {
                    switch self {
                    case .merged: .merged
                    case .carried: .carried
                    case .closed: .closed
                    default: .open
                    }
                }
            }

            public var number: Int
            public var url: String
            public var state: State
            public var since: TimeInterval

            public init(number: Int, url: String, state: State, since: TimeInterval) {
                self.number = number
                self.url = url
                self.state = state
                self.since = since
            }
        }

        /// The open tasks in its feature and those of its sessions still open elsewhere, each once.
        public let sessions: [Session]
        /// Its sessions whose task closed.
        public let closed: Set<String>
        /// The titles of the sessions planned in its feature.
        public let planned: [String]
        /// Its sessions' pull requests and those its journal holds, as last read, each once: the app reads one until a
        /// nightly carries it.
        public let pullRequests: [PullRequest]
        /// Where the Lead read the brief it proposed.
        public let source: String?
        /// The title of the product task it comes after, until that one is delivered.
        public let awaited: String?

        public init(
            sessions: [Session] = [], closed: Set<String> = [], planned: [String] = [], pullRequests: [PullRequest] = [],
            source: String? = nil, awaited: String? = nil
        ) {
            var seen = Set<String>()
            self.sessions = sessions.filter { seen.insert($0.workspaceID).inserted }
            self.closed = closed
            self.planned = planned
            self.pullRequests = pullRequests.filter { seen.insert($0.url).inserted }
            self.source = source
            self.awaited = awaited
        }

        func covers(_ sessions: [ProductTask.Session]) -> Bool {
            sessions.allSatisfy { session in
                closed.contains(session.workspaceID) || self.sessions.contains { $0.workspaceID == session.workspaceID }
            }
        }
    }

    public struct Reading: Hashable, Sendable {
        public enum Station: Sendable {
            case brief, build, proof
        }

        public enum State: Sendable {
            case dropped, needsUser, failed, working, delivered, yours, waiting, ready, unattended
        }

        /// The station its phrase is about: the ones before are done, and so is this one once delivered.
        public let station: Station
        public let state: State
        public let phrase: String
        /// When the state began, for the row's clock.
        public let since: TimeInterval?
    }

    /// Its work stopped: no pull request is open, and each session merged its own or closed; one without any closed
    /// or sent its result.
    func isBuilt(_ evidence: Evidence) -> Bool {
        !sessions.isEmpty && evidence.covers(sessions) && !pullRequests.contains { $0.standing == .open }
            && sessions.allSatisfy { session in
                let live = evidence.sessions.first { $0.workspaceID == session.workspaceID }
                guard let url = session.pullRequest else { return live?.hasReported ?? true }
                guard let pullRequest = pullRequests.first(where: { $0.url == url }) else { return false }
                return live == nil || pullRequest.mergedAt != nil
            }
    }

    /// A nightly carries all it merged.
    var isCarried: Bool { lastMerge != nil && !pullRequests.contains { $0.standing == .merged } }

    var lastMerge: TimeInterval? { pullRequests.compactMap(\.mergedAt).max() }

    /// How a task settled with `evidence` reads. One ladder: the first rung that fits gives the station, the state,
    /// the phrase and the clock, so they can't disagree. What stops an agent comes first, then what failed, then
    /// work in progress; what is the user's comes before what only waits.
    func reading(_ evidence: Evidence) -> Reading {
        let isBuilt = isBuilt(evidence)
        let reads = { (state: Reading.State, phrase: String, since: TimeInterval?) in
            Reading(station: hasBrief ? .build : .brief, state: state, phrase: phrase, since: since)
        }
        let proves = { (state: Reading.State, phrase: String, since: TimeInterval?) in
            Reading(station: .proof, state: state, phrase: phrase, since: since)
        }
        if isNewer { return reads(.waiting, "Kept by a newer Nirux", nil) }
        if isDropped { return reads(.dropped, "Dropped", nil) }
        for session in evidence.sessions {
            if case .needsUser(let question) = session.state { return reads(.needsUser, "Needs you · “\(question)”", session.since) }
        }
        for session in evidence.sessions {
            if case .failed(let failure) = session.state { return reads(.failed, failure, session.since) }
        }
        let open = evidence.pullRequests.filter { read in pullRequests.contains { $0.url == read.url && $0.standing == .open } }
        for pullRequest in open {
            switch pullRequest.state {
            case .conflicts: return reads(.failed, "Conflicts with main · #\(pullRequest.number)", pullRequest.since)
            case .checksFailed(let check): return reads(.failed, "Checks failed: \(check) · #\(pullRequest.number)", pullRequest.since)
            default: continue
            }
        }
        let working = evidence.sessions.filter { $0.state == .working }
        if let first = working.first {
            let phrase = working.count > 1 ? "Working · \(working.count) sessions" : "Working · \(first.title)"
            return reads(.working, phrase, working.map(\.since).min())
        }
        for criterion in criteria {
            if case .refuted(let witness, let time) = criterion.proof { return proves(.failed, "Doesn’t work · \(witness.note)", time) }
        }
        if !isTaken { return reads(.yours, "Yours · a brief from \(evidence.source ?? "the Lead") to take", nil) }
        if !hasBrief { return reads(.yours, brief.isEmpty ? "Yours · write the brief" : "Yours · say what proves it", nil) }
        if let waiting = open.first {
            let words = switch waiting.state {
            case .inMergeTrain: "In the merge train"
            case .checksRunning: "Checks running"
            default: "Ready to merge"
            }
            return reads(.waiting, "\(words) · #\(waiting.number)", waiting.since)
        }
        if let deliveredAt { return proves(.delivered, "Delivered", deliveredAt) }
        if isBuilt {
            let asked = criteria.filter { $0.proof == nil }
            if lastMerge != nil, !isCarried, asked.contains(where: { $0.means == .nightly }) {
                return proves(.waiting, "Waiting for the nightly", lastMerge)
            }
            if let mine = asked.first, asked.allSatisfy({ $0.means == .attestation }) {
                return proves(.yours, "Yours · attest “\(mine.text)”", lastMerge)
            }
        }
        if let awaited = evidence.awaited { return reads(.waiting, "After “\(awaited)”", nil) }
        if let planned = evidence.planned.first { return reads(.yours, "Yours · start “\(planned)”", nil) }
        if sessions.isEmpty { return reads(.ready, "Ready · not started", nil) }
        return reads(.unattended, "No one on it", events.last?.time)
    }
}
