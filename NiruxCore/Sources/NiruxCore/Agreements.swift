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

    /// A message the user sent an agent, or the merge queue's sheet they
    /// confirmed.
    public struct Note: Codable, Equatable, Sendable {
        public struct Place: Codable, Equatable, Sendable {
            public let workspaceID: String
            public let agentUUID: String?
            public let isLead: Bool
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
        /// Nil: the merge queue's sheet.
        public let place: Place?
        /// What the question it answers asked to merge, at the heads on
        /// screen then.
        public let asked: [Version]

        /// `message`: nil when nothing proves the user typed all of it.
        public init(at time: TimeInterval, message: String?, place: Place, asked: [Version]) {
            at = time
            word = message.map { AgreementPhrases.word($0, answersMerge: !asked.isEmpty) } ?? .other
            words = word == .other ? nil : message
            self.place = place
            self.asked = asked
        }

        /// Start, on the queue's sheet.
        public init(confirmedAt time: TimeInterval, _ versions: [Version]) {
            (at, word, words, place, asked) = (time, .yes, nil, nil, versions)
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

    /// A merge the queue is about to ask GitHub for.
    public struct Intent: Codable, Equatable, Sendable {
        /// Past this, a merge of the same head is someone else's.
        static let answeredWithin: TimeInterval = 600

        public let at: TimeInterval
        public let pullRequest: PullRequest
        /// The confirmed head, then the queue's own updates of it.
        public let heads: [String]

        public init(at time: TimeInterval, pullRequest: PullRequest, heads: [String]) {
            at = time
            self.pullRequest = pullRequest
            self.heads = heads.map { $0.lowercased() }
        }

        func made(_ merge: Merge) -> Bool {
            pullRequest == merge.pullRequest && heads.contains(merge.head) && abs(merge.mergedAt - at) < Self.answeredWithin
        }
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
        public let isByQueue: Bool
    }

    /// One line of a space's log.
    public enum Line: Codable, Equatable, Sendable {
        /// Nirux notes the space's messages from here on.
        case began(at: TimeInterval)
        case note(Note)
        case intent(Intent)
        case judged(Judged)
        /// GitHub's merges were read, whole, as of then.
        case read(at: TimeInterval, repository: String)

        public var at: TimeInterval {
            switch self {
            case .began(let at), .read(let at, _): at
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

        public private(set) var judged: [Judged] = []
        /// The space's messages, and the other spaces'.
        private var notes: [Note] = []
        private var intents: [Intent] = []
        private var reads: [String: TimeInterval] = [:]
        private let began: TimeInterval?
        /// Every message since then is noted.
        private let isWholeSince: TimeInterval?

        /// `lines`: nil in the place of one that can't be read. `others`: the
        /// other spaces' notes, an agent there may merge here.
        public init(_ lines: [Line?], others: [Note] = []) {
            let read = lines.compactMap { $0 }
            began = read.map(\.at).min()
            isWholeSince = lines.suffix(while: { $0 != nil }).compactMap { $0?.at }.min()
            for line in read {
                switch line {
                case .began: break
                case .note(let note): notes.append(note)
                case .intent(let intent): intents.append(intent)
                case .judged(let merge): judged.append(merge)
                case .read(let at, let repository): reads[repository] = max(at, reads[repository] ?? at)
                }
            }
            notes = (notes + others).sorted { $0.at < $1.at }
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
                let intent = intents.last { $0.made(merge) }
                let (verdict, note) = verdict(on: merge, intent: intent)
                let line = Judged(at: now, merge: merge, verdict: verdict, note: note, isByQueue: intent != nil)
                judged.append(line)
                return line
            }
        }

        private func verdict(on merge: Merge, intent: Intent?) -> (Verdict, Note?) {
            let pullRequest = merge.pullRequest
            // GitHub cuts the second: a message in it may have come first.
            let end = intent?.at ?? merge.mergedAt + 1
            let before = notes.filter { $0.at >= merge.openedAt && $0.at < end }
            let taken = Set(judged.filter { $0.verdict == .agreed }.compactMap(\.note?.at))
            let free = before.filter { note in !taken.contains(note.at) || note.asks(of: pullRequest) }
            let deciding = free.last { $0.asks(of: pullRequest) || $0.answer(on: pullRequest).word == .no }
            guard let note = deciding ?? free.last(where: { $0.isNear(pullRequest) }) ?? free.last else {
                if let last = before.last { return (.reused, last) }
                return (isWholeSince.map { $0 <= merge.openedAt } == true ? .none : .unclear, nil)
            }
            let answer = note.answer(on: pullRequest)
            switch answer.word {
            case .no: return (.refused, note)
            case .yes where note.at < merge.mergedAt:
                guard let head = answer.head else { return (.unclear, note) }
                return (([merge.head] + (intent?.heads ?? [])).contains(head) ? .agreed : .changed, note)
            case .yes, .other: return (.unclear, note)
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
    /// `read` on GitHub, whichever came last by then. Nil when a later read
    /// shows one that may have come first.
    public static func headOnScreen(askedAt: TimeInterval, pushed: KnownHead?, read: KnownHead?) -> String? {
        guard let known = [pushed, read].compactMap({ $0 }).filter({ $0.at <= askedAt }).max(by: { $0.at < $1.at }) else { return nil }
        let moved = [pushed, read].compactMap { $0 }.filter { $0.at > askedAt && $0.head != known.head }
        // A push moves it when it happens; a read says so only later.
        return moved.isEmpty || moved.contains { $0 == pushed } ? known.head : nil
    }
}

private extension Array {
    func suffix(while matches: (Element) -> Bool) -> ArraySlice<Element> {
        self[(lastIndex { !matches($0) }.map { $0 + 1 } ?? startIndex)...]
    }
}
