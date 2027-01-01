import Foundation

extension Agreement {
    /// What merged in a space without asking the user while they were away, and they weren't told of yet
    /// (docs/design/agreements.md, "While you were away"; Specs/Agreements/Recap.tla).
    public struct Recap: Equatable, Sendable {
        private enum Answer { case none, refused, merged, notListed }

        /// In the order GitHub was asked.
        public let merged: [Intent]
        /// What the log doesn't say came of them.
        public let unanswered: [Intent]

        /// `lines`: the space's log, nil in the place of one that can't be read.
        public init(_ lines: [Line?]) {
            // Another for the same pull request takes its place.
            var calls: [PullRequest: (intent: Intent, answer: Answer)] = [:]
            for line in lines.compactMap({ $0 }) {
                switch line {
                case .intent(let intent) where intent.isRefused: calls[intent.pullRequest]?.answer = .refused
                case .intent(let intent): calls[intent.pullRequest] = (intent, .none)
                case .judged(let judged):
                    guard case .merge(let merge, _, _, _) = judged.subject, let call = calls[merge.pullRequest],
                          call.answer != .refused, call.intent.made(merge) else { continue }
                    calls[merge.pullRequest]?.answer = .merged
                case .read(let at, let repository):
                    for (pullRequest, call) in calls where pullRequest.repository == repository && call.answer == .none && call.intent.settlesAt < at {
                        calls[pullRequest]?.answer = .notListed
                    }
                // Even one GitHub refused: an earlier call took effect.
                case .merged(_, let pullRequests): pullRequests.forEach { calls[$0]?.answer = .merged }
                case .told(_, let pullRequests): pullRequests.forEach { calls[$0] = nil }
                case .began, .gap, .note, .act: break
                }
            }
            let owed = calls.values.filter { $0.intent.isBySetting == true && $0.intent.awaySince != nil }
                .sorted { ($0.intent.at, $0.intent.pullRequest.number) < ($1.intent.at, $1.intent.pullRequest.number) }
            merged = owed.filter { $0.answer == .merged }.map(\.intent)
            unanswered = owed.filter { $0.answer == .none }.map(\.intent)
        }
    }
}

extension Agreement.Log {
    /// GitHub's list has the merge this call made.
    public func lists(_ intent: Agreement.Intent) -> Bool {
        judged.contains { judged in
            guard case .merge(let merge, _, _, _) = judged.subject else { return false }
            return intent.made(merge)
        }
    }
}

extension Agreement.Intent {
    /// A merge GitHub doesn't list from then on wasn't made by this call: the verdict on one is kept a minute after it.
    var settlesAt: TimeInterval { at + Self.answeredWithin + 60 }
}
