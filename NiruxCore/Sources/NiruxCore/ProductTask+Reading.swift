import Foundation

extension ProductTask {
    /// What Nirux reads around a task when it looks: the sessions in its feature, their pull requests, the nightly,
    /// its place in the plan. Nobody types any of it.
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
            public var pullRequest: Int?
            /// It sent its result: with no pull request, that ends it.
            public var hasReported: Bool

            public init(
                workspaceID: String, title: String, state: State, since: TimeInterval, pullRequest: Int? = nil, hasReported: Bool = false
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
                case over(ProductTask.PullRequest.Outcome)

                var outcome: ProductTask.PullRequest.Outcome? {
                    if case .over(let outcome) = self { outcome } else { nil }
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

        /// The open tasks in its feature.
        public var sessions: [Session]
        /// The titles of the sessions planned there.
        public var planned: [String]
        /// Those of its sessions, open or closed.
        public var pullRequests: [PullRequest]
        /// The pull requests a nightly carries.
        public var carried: Set<Int>
        /// Where the Lead read the brief it proposed.
        public var source: String?
        /// The title of the product task it comes after, until that one is delivered.
        public var awaited: String?

        public init(
            sessions: [Session] = [], planned: [String] = [], pullRequests: [PullRequest] = [], carried: Set<Int> = [],
            source: String? = nil, awaited: String? = nil
        ) {
            self.sessions = sessions
            self.planned = planned
            self.pullRequests = pullRequests
            self.carried = carried
            self.source = source
            self.awaited = awaited
        }
    }

    public struct Reading: Hashable, Sendable {
        public enum Station: Sendable {
            case brief, build, proof
        }

        public enum State: Sendable {
            case dropped, needsUser, failed, working, delivered, yours, waiting, ready, unattended
        }

        /// The station it is at: the ones before are done, and so is this one once delivered.
        public let station: Station
        public let state: State
        public let phrase: String
        /// When the state began, for the row's clock.
        public let since: TimeInterval?
    }

    /// Its sessions are over and their pull requests on main: a closed session is over, an idle one once its pull
    /// request merged or, with none, once it reported. True only of a task settled with `evidence`.
    func isBuilt(_ evidence: Evidence) -> Bool {
        let merged = Set(pullRequests.filter { $0.mergedAt != nil }.map(\.number))
        return !sessions.isEmpty && pullRequests.allSatisfy { $0.outcome != nil }
            && evidence.sessions.allSatisfy { $0.state == .idle && ($0.pullRequest.map(merged.contains) ?? $0.hasReported) }
    }

    /// A nightly carries all it built.
    func isCarried(_ evidence: Evidence) -> Bool {
        isBuilt(evidence) && pullRequests.allSatisfy { $0.mergedAt == nil || evidence.carried.contains($0.number) }
    }

    var lastMerge: TimeInterval? { pullRequests.compactMap(\.mergedAt).max() }

    /// How the task reads once settled with `evidence`. One ladder: the first rung that fits gives the state, its
    /// phrase and its clock, so the three can't disagree. What stops an agent comes first, then what failed, then
    /// work in progress; what is the user's comes before what only waits.
    public func reading(_ evidence: Evidence, at time: TimeInterval) -> Reading {
        var task = self
        task.settle(evidence, at: time)
        return task.rung(evidence)
    }

    private func rung(_ evidence: Evidence) -> Reading {
        let hasBrief = isTaken && !brief.isEmpty && !criteria.isEmpty
        let isBuilt = isBuilt(evidence)
        let station: Reading.Station = deliveredAt != nil || hasBrief && isBuilt ? .proof : hasBrief ? .build : .brief
        let reads = { (state: Reading.State, phrase: String, since: TimeInterval?) in
            Reading(station: station, state: state, phrase: phrase, since: since)
        }
        if isDropped { return reads(.dropped, "Dropped", nil) }
        for session in evidence.sessions {
            if case .needsUser(let question) = session.state { return reads(.needsUser, "Needs you · “\(question)”", session.since) }
        }
        for session in evidence.sessions {
            if case .failed(let failure) = session.state { return reads(.failed, failure, session.since) }
        }
        let open = evidence.pullRequests.filter { $0.state.outcome == nil }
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
            if case .refuted(let witness, let time) = criterion.proof { return reads(.failed, "Doesn’t work · \(witness.note)", time) }
        }
        if let deliveredAt { return reads(.delivered, "Delivered", deliveredAt) }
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
        if isBuilt {
            let asked = criteria.filter { $0.proof == nil }
            if asked.contains(where: { $0.means != .attestation }) { return reads(.waiting, "Waiting for the nightly", lastMerge) }
            if let mine = asked.first { return reads(.yours, "Yours · attest “\(mine.text)”", lastMerge) }
        }
        if let awaited = evidence.awaited { return reads(.waiting, "After “\(awaited)”", nil) }
        if let planned = evidence.planned.first { return reads(.yours, "Yours · start “\(planned)”", nil) }
        if sessions.isEmpty { return reads(.ready, "Ready · not started", nil) }
        return reads(.unattended, "No one on it", events.last?.time)
    }
}
