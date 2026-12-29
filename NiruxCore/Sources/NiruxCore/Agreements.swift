import Foundation

/// The user's go for each merge (docs/design/agreements.md): what they wrote,
/// what Nirux did, what GitHub says happened, and the verdict. It observes
/// only. Specs/Agreements models it.
public enum Agreement {
    public struct PullRequest: Codable, Hashable, Sendable {
        /// `owner/name`, lowercased.
        public let repository: String
        public let number: Int

        public init(repository: String, number: Int) {
            self.repository = repository.lowercased()
            self.number = number
        }
    }

    public struct Version: Codable, Hashable, Sendable {
        public let pullRequest: PullRequest
        /// Nil when Nirux didn't know it.
        public let head: String?

        public init(_ pullRequest: PullRequest, head: String?) {
            self.pullRequest = pullRequest
            self.head = head?.lowercased()
        }
    }

    public enum Word: String, Codable, Sendable { case yes, no, other }

    /// What the agent had asked when a message went.
    public enum Question: Equatable, Sendable {
        /// To merge these, at the heads on screen then.
        case toMerge([Version])
        case somethingElse
        /// None, or one Nirux doesn't know of.
        case unknown
    }

    /// A message the user sent an agent, or their click on the merge queue.
    public struct Note: Codable, Equatable, Sendable {
        public struct Place: Codable, Equatable, Sendable {
            public let workspaceID: String
            public let agentUUID: String?
            public fileprivate(set) var isLead: Bool
            /// The pull request of the agent's own task.
            public let pullRequest: PullRequest?

            public init(workspaceID: String, agentUUID: String?, isLead: Bool, pullRequest: PullRequest?) {
                self.workspaceID = workspaceID
                self.agentUUID = agentUUID
                self.isLead = isLead
                self.pullRequest = pullRequest
            }
        }

        public let at: TimeInterval
        public let word: Word
        /// The message, only when it is a recognised yes or no.
        public let words: String?
        /// Nil: the merge queue.
        public private(set) var place: Place?
        /// What it answers for: the `toMerge` of its question, or what the
        /// queue held.
        public let asked: [Version]

        /// `message`: nil when nothing proves the user typed all of it.
        public init(at time: TimeInterval, message: String?, place: Place, question: Question) {
            at = time
            word = message.map { AgreementPhrases.word($0, answering: question) } ?? .other
            words = word == .other ? nil : message
            self.place = place
            asked = if case .toMerge(let versions) = question { versions } else { [] }
        }

        /// The merge queue's Start (yes) or Stop (no).
        public init(queueAt time: TimeInterval, _ word: Word, _ versions: [Version]) {
            (at, self.word, words, place, asked) = (time, word, nil, nil, versions)
        }

        /// Another space's Lead merges nothing here.
        var fromAnotherSpace: Note {
            var note = self
            note.place?.isLead = false
            return note
        }

        func asks(of pullRequest: PullRequest) -> Bool { asked.contains { $0.pullRequest == pullRequest } }

        /// It went to the Lead, or to the agent of the pull request's task.
        func isNear(_ pullRequest: PullRequest) -> Bool { place?.isLead == true || place?.pullRequest == pullRequest }

        /// What it says of one pull request: an answer about others, or a no
        /// said to another task's agent, says nothing of it.
        func answer(on pullRequest: PullRequest) -> (word: Word, head: String?) {
            if let version = asked.first(where: { $0.pullRequest == pullRequest }) { return (word, version.head) }
            return (word == .no && asked.isEmpty && isNear(pullRequest) ? .no : .other, nil)
        }
    }

    /// A merge the queue is about to ask GitHub for, or one it was refused.
    public struct Intent: Codable, Equatable, Sendable {
        /// Past this, a merge of the same head is someone else's.
        static let answeredWithin: TimeInterval = 600

        public let at: TimeInterval
        public let pullRequest: PullRequest
        /// The confirmed head, then the queue's own updates of it.
        public let heads: [String]
        public let isRefused: Bool
        /// Its own task queued it, which is no word of the user's. Nil in a log from before tasks could.
        public let isAskedByTask: Bool?

        public init(at time: TimeInterval, pullRequest: PullRequest, heads: [String], isRefused: Bool, isAskedByTask: Bool = false) {
            at = time
            self.pullRequest = pullRequest
            self.heads = heads.map { $0.lowercased() }
            self.isRefused = isRefused
            self.isAskedByTask = isAskedByTask
        }

        func isOf(_ merge: Merge) -> Bool { pullRequest == merge.pullRequest && heads.contains(merge.head) }

        func made(_ merge: Merge) -> Bool { isOf(merge) && abs(merge.mergedAt - at) < Self.answeredWithin }
    }

    /// A merge as GitHub lists it, its times down to the second.
    public struct Merge: Codable, Equatable, Sendable {
        public let pullRequest: PullRequest
        public let title: String
        public let url: String
        public let head: String
        public let openedAt: TimeInterval
        public let mergedAt: TimeInterval

        public init(pullRequest: PullRequest, title: String, url: String, head: String, openedAt: TimeInterval, mergedAt: TimeInterval) {
            self.pullRequest = pullRequest
            self.title = title
            self.url = url
            self.head = head.lowercased()
            self.openedAt = openedAt
            self.mergedAt = mergedAt
        }
    }

    public enum Verdict: String, Codable, Sendable {
        case agreed
        /// The yes was for another version.
        case changed
        /// The user wrote something, or may have: Nirux doesn't guess what.
        case unclear
        case refused
        /// The only yes was for another merge.
        case reused
        /// No agent of the space got a word from the user since it was opened.
        case none
    }

    public struct Judged: Codable, Equatable, Sendable {
        public let at: TimeInterval
        public let merge: Merge
        public let verdict: Verdict
        /// The message the verdict is about.
        public let note: Note?
        /// The last one after that answer, before the merge.
        public let later: Note?
        public let isByQueue: Bool
        /// See `Intent`.
        public let isAskedByTask: Bool?
    }

    /// One line of a space's log.
    public enum Line: Codable, Equatable, Sendable {
        /// Nirux notes the space's messages from here on.
        case began(at: TimeInterval)
        /// One before may be missing.
        case gap(at: TimeInterval)
        case note(Note)
        case intent(Intent)
        case judged(Judged)
        /// GitHub's merges were read, whole, as of then.
        case read(at: TimeInterval, repository: String)

        public var at: TimeInterval {
            switch self {
            case .began(let at), .gap(let at), .read(let at, _): at
            case .note(let note): note.at
            case .intent(let intent): intent.at
            case .judged(let judged): judged.at
            }
        }
    }
}

extension Agreement {
    /// A space's log, read.
    public struct Log: Sendable {
        /// GitHub may list a merge late: what it says of this long ago is
        /// read again.
        static let overlap: TimeInterval = 86_400
        /// How far this Mac's clock and GitHub's may be apart.
        static let clockSlack: TimeInterval = 5

        public private(set) var judged: [Judged] = []
        /// Every space's.
        private var notes: [Note] = []
        private var intents: [Intent] = []
        /// Those GitHub didn't refuse.
        private var calls: [Intent] = []
        private var reads: [String: TimeInterval] = [:]
        private let began: TimeInterval?
        /// Every message since then is noted.
        private let isWholeSince: TimeInterval?

        /// `lines`: nil in the place of one that can't be read. `others`: the
        /// other spaces' logs, an agent or a queue there may merge here.
        public init(_ lines: [Line?], others: [[Line?]] = []) {
            began = lines.compactMap { $0?.at }.min()
            isWholeSince = began.map { ([lines] + others).compactMap(Self.lastGap).reduce($0, max) }
            for line in lines.compactMap({ $0 }) {
                switch line {
                case .began, .gap, .note, .intent: break
                case .judged(let merge): judged.append(merge)
                case .read(let at, let repository): reads[repository] = max(at, reads[repository] ?? at)
                }
            }
            for (space, lines) in ([lines] + others).enumerated() {
                for line in lines.compactMap({ $0 }) {
                    if case .note(let note) = line { notes.append(space == 0 ? note : note.fromAnotherSpace) }
                    if case .intent(let intent) = line { intents.append(intent) }
                }
            }
            notes.sort { $0.at < $1.at }
            intents.sort { $0.at < $1.at }
            for intent in intents {
                if !intent.isRefused {
                    calls.append(intent)
                } else if let refused = calls.lastIndex(where: { $0.pullRequest == intent.pullRequest }) {
                    calls.remove(at: refused)
                }
            }
        }

        /// From when on no line is missing, nil when none ever was.
        private static func lastGap(in lines: [Line?]) -> TimeInterval? {
            lines.lastIndex { line in
                switch line {
                case nil, .gap: true
                default: false
                }
            }.map { lines[$0...].compactMap { $0?.at }.min() ?? .infinity }
        }

        /// From when to read a repository's merges: nil before Nirux noted
        /// anything here.
        public func readsMerges(of repository: String) -> TimeInterval? {
            began.map { max($0, (reads[repository.lowercased()] ?? $0) - Self.overlap) }
        }

        /// The verdicts on those of `merges` that have none yet, oldest
        /// first: a yes one of them takes is no other's.
        public mutating func judge(_ merges: [Merge], at now: TimeInterval) -> [Judged] {
            var done = Set(judged.map(\.merge.pullRequest))
            let new = merges.filter { $0.mergedAt >= began ?? .infinity }.sorted { $0.mergedAt < $1.mergedAt }
                .filter { done.insert($0.pullRequest).inserted }
            return new.map { merge in
                let (verdict, note) = verdict(on: merge)
                let call = calls.last { $0.made(merge) }
                let later = notes.last { $0.isNear(merge.pullRequest) && $0.at < merge.mergedAt }.flatMap { last in
                    note.map { $0.at < last.at } == true ? last : nil
                }
                let line = Judged(at: now, merge: merge, verdict: verdict, note: note, later: later, isByQueue: call != nil,
                                  isAskedByTask: call?.isAskedByTask)
                judged.append(line)
                return line
            }
        }

        private func verdict(on merge: Merge) -> (Verdict, Note?) {
            let pullRequest = merge.pullRequest
            // A click on the queue about other pull requests is no word to an agent.
            let near = notes.filter {
                $0.at >= merge.openedAt - Self.clockSlack && $0.at < merge.mergedAt + Self.clockSlack
                    && ($0.place != nil || $0.asks(of: pullRequest))
            }
            let taken = Set(judged.filter { $0.verdict == .agreed }.compactMap(\.note?.at))
            let free = near.filter { note in !taken.contains(note.at) || note.asks(of: pullRequest) }
            let deciding = free.last {
                (merge.openedAt..<merge.mergedAt).contains($0.at) && ($0.asks(of: pullRequest) || $0.answer(on: pullRequest).word == .no)
            }
            guard let deciding else {
                if let note = free.last(where: { $0.isNear(pullRequest) }) ?? free.last { return (.unclear, note) }
                if let last = near.last { return (.reused, last) }
                return (isWholeSince.map { $0 <= merge.openedAt } == true ? .none : .unclear, nil)
            }
            let answer = deciding.answer(on: pullRequest)
            switch answer.word {
            case .no: return (.refused, deciding)
            case .other: return (.unclear, deciding)
            case .yes:
                guard let head = answer.head else { return (.unclear, deciding) }
                let heads = intents.filter { $0.isOf(merge) }.flatMap(\.heads) + [merge.head]
                return (heads.contains(head) ? .agreed : .changed, deciding)
            }
        }
    }

    /// The pull requests a question asks to merge: `#12`, `owner/name#12` or
    /// a link. Empty when it asks anything else.
    public static func mergesAsked(in question: String) -> [(repository: String?, number: Int)] {
        AgreementPhrases.mergesAsked(in: question)
    }

    /// A pull request's head, and since when Nirux knew it.
    public struct KnownHead: Equatable, Sendable {
        public let head: String
        public let at: TimeInterval

        public init(_ head: String, at: TimeInterval) {
            self.head = head.lowercased()
            self.at = at
        }
    }

    /// The head on screen when a question was asked: `pushed` from this Mac or
    /// `read` on GitHub, whichever came last by then. Nil when one Nirux
    /// learned of later may have come first: a fetch moves `pushed` too.
    public static func headOnScreen(askedAt: TimeInterval, pushed: KnownHead?, read: KnownHead?) -> String? {
        guard let known = [pushed, read].compactMap({ $0 }).filter({ $0.at <= askedAt }).max(by: { $0.at < $1.at }) else { return nil }
        return [pushed, read].contains { $0.map { $0.at > askedAt && $0.head != known.head } == true } ? nil : known.head
    }
}
