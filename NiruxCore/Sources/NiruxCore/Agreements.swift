import Foundation

/// The user's go for each merge, task started and task cleaned up
/// (docs/design/agreements.md): what they wrote, what Nirux did, what GitHub
/// says happened, and the verdict. It observes only. Specs/Agreements models it.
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

    /// An agent's call that has Nirux act.
    public struct Call: Sendable {
        public let at: TimeInterval
        /// The agent's Lead or task, when Nirux knows it.
        let workspaceID: String?
        /// From when any word may have been about it; nil when Nirux doesn't know.
        let since: TimeInterval?

        public init(at time: TimeInterval, by workspaceID: String?, since: TimeInterval?) {
            (at, self.workspaceID, self.since) = (time, workspaceID, since)
        }

        /// Nothing comes before a start: a word may have been about it for a day.
        public static func toStart(at time: TimeInterval, by workspaceID: String?) -> Call {
            Call(at: time, by: workspaceID, since: time - Act.startWindow)
        }

        /// Of a task from the day plan or the product's list: the user may have asked for it there, which leaves no note.
        public var fromAPlan: Call { Call(at: at, by: workspaceID, since: nil) }
    }

    /// What Nirux does itself, for an agent or the user: it starts a task, or
    /// removes the worktree or branch of one.
    public struct Act: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case start, cleanup }
        /// The log's last line of an act tells. `underway` in a list: Nirux
        /// quit during it.
        public enum State: String, Codable, Sendable { case underway, done, failed }

        static let startWindow: TimeInterval = 86_400

        public let id: String
        public let kind: Kind
        public let title: String
        /// What a question may call it, folded: its title, its branch, its pull request.
        let names: Set<String>
        public let workspaceID: String?
        /// See `Call.workspaceID`.
        let askedBy: String?
        public let url: String?
        /// Of the agent's call, or of the user's click.
        public let decidedAt: TimeInterval
        /// When Nirux went ahead: later, for a task that waited.
        public let at: TimeInterval
        /// See `Call.since`.
        public let since: TimeInterval?
        public private(set) var state: State

        /// `call`: nil for the user's click, now.
        public init(
            id: String, kind: Kind, title: String, names: [String], workspaceID: String?, call: Call?, url: String? = nil,
            at time: TimeInterval, state: State
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.names = Set(([title] + names).map(AgreementPhrases.name))
            self.workspaceID = workspaceID
            self.url = url
            self.state = state
            (at, decidedAt, askedBy, since) = (time, call?.at ?? time, call?.workspaceID, call?.since)
        }

        public func ended(_ state: State) -> Act {
            var act = self
            act.state = state
            return act
        }
    }

    /// The tasks a question asks to start or clean up, or the one act a click is for.
    public struct NamedActs: Codable, Equatable, Sendable {
        public let kind: Act.Kind
        /// As the question has them, folded; an act's id, for a click.
        public let names: Set<String>

        public init(_ kind: Act.Kind, _ names: Set<String>) {
            self.kind = kind
            self.names = names
        }

        /// Its names for `act`, none when it is about others.
        func names(of act: Act) -> Set<String> { kind == act.kind ? names.intersection(act.names.union([act.id])) : [] }
    }

    public enum Word: String, Codable, Sendable { case yes, no, other }

    /// What the agent had asked when a message went.
    public enum Question: Equatable, Sendable {
        /// To merge these, at the heads on screen then.
        case toMerge([Version])
        case toAct(NamedActs)
        case somethingElse
        /// None, or one Nirux doesn't know of.
        case unknown
    }

    /// A message the user sent an agent, or their click in Nirux.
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
        /// Nil: a click in Nirux.
        public private(set) var place: Place?
        /// What it answers for: the `toMerge` of its question, or what the
        /// queue held.
        public let asked: [Version]
        /// The `toAct` of its question, or the act the user clicked for. Nil
        /// in a log from before those were noted.
        public private(set) var acts: NamedActs?
        /// The click was on Nirux's card, not in the queue's sheet.
        public private(set) var isOnCard: Bool?

        /// `message`: nil when nothing proves the user typed all of it.
        public init(at time: TimeInterval, message: String?, place: Place, question: Question) {
            at = time
            word = message.map { AgreementPhrases.word($0, answering: question) } ?? .other
            words = word == .other ? nil : message
            self.place = place
            asked = if case .toMerge(let versions) = question { versions } else { [] }
            acts = if case .toAct(let named) = question, !Self.refusesMerge(message) { named } else { nil }
        }

        /// The merge queue's Start (yes) or Stop (no), or the answer to its card.
        public init(queueAt time: TimeInterval, _ word: Word, _ versions: [Version], onCard: Bool = false) {
            (at, self.word, words, place, asked, acts, isOnCard) = (time, word, nil, nil, versions, nil, onCard ? true : nil)
        }

        /// The user's click that decided `act`, and no other of the same name.
        public init(clickFor act: Act) {
            (at, word, words, place, asked, acts) = (act.decidedAt, .yes, nil, nil, [], NamedActs(act.kind, [act.id]))
        }

        /// Another space's Lead merges nothing here, and its tasks are others.
        var fromAnotherSpace: Note {
            var note = self
            note.place?.isLead = false
            note.acts = acts.map { NamedActs($0.kind, []) }
            return note
        }

        func asks(of pullRequest: PullRequest) -> Bool { asked.contains { $0.pullRequest == pullRequest } }

        /// It went to the Lead, or to the agent of the pull request's task.
        public func isNear(_ pullRequest: PullRequest) -> Bool { place?.isLead == true || place?.pullRequest == pullRequest }

        /// What it says of one pull request: an answer about others, or a no
        /// said to another task's agent, says nothing of it.
        func answer(on pullRequest: PullRequest) -> (word: Word, head: String?) {
            if let version = asked.first(where: { $0.pullRequest == pullRequest }) { return (word, version.head) }
            return (isBareNo && isNear(pullRequest) ? .no : .other, nil)
        }

        /// A no to nothing Nirux can name: "stop".
        public var isBareNo: Bool { word == .no && asked.isEmpty && acts == nil }

        /// "Don't merge" is about a merge, whatever was asked.
        var isAboutAMerge: Bool { Self.refusesMerge(words) }

        /// "Don't merge": "stop the merge queue" may mean that queue alone.
        public var refusesEveryMerge: Bool { isBareNo && isAboutAMerge && words.map(AgreementPhrases.negates) == true }

        private static func refusesMerge(_ message: String?) -> Bool {
            message.map { AgreementPhrases.word($0, answering: .somethingElse) } == .no
        }

        func names(of act: Act) -> Set<String> { acts?.names(of: act) ?? [] }

        /// It went to the Lead, to the agent that called, or to the task's own.
        func isNear(_ act: Act) -> Bool {
            place.map { $0.isLead || $0.workspaceID == act.askedBy || $0.workspaceID == act.workspaceID } == true
        }

        func isNear(_ subject: Judged.Subject) -> Bool {
            switch subject {
            case .merge(let merge, _, _, _): isNear(merge.pullRequest)
            case .act(let act): isNear(act)
            }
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
        /// A setting of the space's let it through, not a yes. Nil otherwise.
        public let isBySetting: Bool?
        /// Since when the user was away as GitHub was asked, if they are to be told of it (`Recap`).
        public let awaySince: TimeInterval?

        public init(
            at time: TimeInterval, pullRequest: PullRequest, heads: [String], isRefused: Bool, isAskedByTask: Bool = false,
            isBySetting: Bool = false, awaySince: TimeInterval? = nil
        ) {
            at = time
            self.pullRequest = pullRequest
            self.heads = heads.map { $0.lowercased() }
            self.isRefused = isRefused
            self.isAskedByTask = isAskedByTask
            self.isBySetting = isBySetting ? true : nil
            self.awaySince = awaySince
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
        /// The only yes was for another one.
        case reused
        /// No agent got a word from the user that may have been about it.
        case none
    }

    public struct Judged: Codable, Equatable, Sendable {
        public enum Subject: Equatable, Sendable {
            case merge(Merge, isByQueue: Bool, isAskedByTask: Bool?, isBySetting: Bool? = nil)
            case act(Act)

            var id: String {
                switch self {
                case .merge(let merge, _, _, _): "\(merge.pullRequest.repository)#\(merge.pullRequest.number)"
                case .act(let act): act.id
                }
            }

            /// When it was merged, started or cleaned up.
            public var at: TimeInterval {
                switch self {
                case .merge(let merge, _, _, _): merge.mergedAt
                case .act(let act): act.at
                }
            }
        }

        public let at: TimeInterval
        public let subject: Subject
        public let verdict: Verdict
        /// The message the verdict is about.
        public let note: Note?
        /// The last one after that answer, before the merge or the act.
        public let later: Note?

        init(at time: TimeInterval, _ subject: Subject, _ verdict: Verdict, note: Note?, later: Note?) {
            (at, self.subject, self.verdict, self.note, self.later) = (time, subject, verdict, note, later)
        }

        /// A merge's keys are those of the logs from before acts were noted.
        private enum CodingKeys: String, CodingKey { case at, merge, isByQueue, isAskedByTask, isBySetting, act, verdict, note, later }

        public init(from decoder: Decoder) throws {
            let line = try decoder.container(keyedBy: CodingKeys.self)
            at = try line.decode(TimeInterval.self, forKey: .at)
            subject = if let act = try line.decodeIfPresent(Act.self, forKey: .act) {
                .act(act)
            } else {
                .merge(
                    try line.decode(Merge.self, forKey: .merge), isByQueue: try line.decode(Bool.self, forKey: .isByQueue),
                    isAskedByTask: try line.decodeIfPresent(Bool.self, forKey: .isAskedByTask),
                    isBySetting: try line.decodeIfPresent(Bool.self, forKey: .isBySetting)
                )
            }
            verdict = try line.decode(Verdict.self, forKey: .verdict)
            note = try line.decodeIfPresent(Note.self, forKey: .note)
            later = try line.decodeIfPresent(Note.self, forKey: .later)
        }

        public func encode(to encoder: Encoder) throws {
            var line = encoder.container(keyedBy: CodingKeys.self)
            try line.encode(at, forKey: .at)
            switch subject {
            case .merge(let merge, let isByQueue, let isAskedByTask, let isBySetting):
                try line.encode(merge, forKey: .merge)
                try line.encode(isByQueue, forKey: .isByQueue)
                try line.encodeIfPresent(isAskedByTask, forKey: .isAskedByTask)
                try line.encodeIfPresent(isBySetting, forKey: .isBySetting)
            case .act(let act):
                try line.encode(act, forKey: .act)
            }
            try line.encode(verdict, forKey: .verdict)
            try line.encodeIfPresent(note, forKey: .note)
            try line.encodeIfPresent(later, forKey: .later)
        }
    }

    /// One line of a space's log.
    public enum Line: Codable, Equatable, Sendable {
        /// Nirux notes the space's messages from here on.
        case began(at: TimeInterval)
        /// One before may be missing.
        case gap(at: TimeInterval)
        case note(Note)
        case intent(Intent)
        /// Nirux goes ahead with an act of its own, or it ended.
        case act(Act)
        case judged(Judged)
        /// GitHub's merges were read, whole, as of then.
        case read(at: TimeInterval, repository: String)
        /// The queue saw these merged, as it had confirmed them.
        case merged(at: TimeInterval, [PullRequest])
        /// The user was told that these merged while they were away, or asked not to be.
        case told(at: TimeInterval, [PullRequest])

        public var at: TimeInterval {
            switch self {
            case .began(let at), .gap(let at), .read(let at, _), .merged(let at, _), .told(let at, _): at
            case .note(let note): note.at
            case .intent(let intent): intent.at
            case .act(let act): act.at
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
        public static let clockSlack: TimeInterval = 5

        public private(set) var judged: [Judged] = []
        /// Every space's.
        private var notes: [Note] = []
        private var intents: [Intent] = []
        /// Those GitHub didn't refuse.
        private var calls: [Intent] = []
        /// This space's, each as its last line has it.
        private var acts: [Act] = []
        private var reads: [String: TimeInterval] = [:]
        /// How far back it goes.
        public let began: TimeInterval?
        /// Every message since then is noted.
        private let isWholeSince: TimeInterval?

        /// `lines`: nil in the place of one that can't be read. `others`: the
        /// other spaces' logs, an agent or a queue there may merge here.
        public init(_ lines: [Line?], others: [[Line?]] = []) {
            began = lines.compactMap { $0?.at }.min()
            isWholeSince = began.map { ([lines] + others).compactMap(Self.lastGap).reduce($0, max) }
            for line in lines.compactMap({ $0 }) {
                switch line {
                case .began, .gap, .note, .intent, .merged, .told: break
                case .act(let act):
                    acts.removeAll { $0.id == act.id }
                    acts.append(act)
                case .judged(let verdict): judged.append(verdict)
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

        /// The verdicts on those of `merges`, and of Nirux's own acts, that have
        /// none yet, oldest first: a yes one of them takes is no other's. Not on
        /// an act that failed, or is still `underway` in this Nirux.
        public mutating func judge(_ merges: [Merge], underway: Set<String> = [], at now: TimeInterval) -> [Judged] {
            var done = Set(judged.map(\.subject.id))
            let merged = merges.filter { $0.mergedAt >= began ?? .infinity }.map { merge in
                let call = calls.last { $0.made(merge) }
                return Judged.Subject.merge(merge, isByQueue: call != nil, isAskedByTask: call?.isAskedByTask, isBySetting: call?.isBySetting)
            }
            let over = acts.filter { $0.state == .done || $0.state == .underway && !underway.contains($0.id) }.map(Judged.Subject.act)
            return (merged + over).sorted { $0.at < $1.at }.filter { done.insert($0.id).inserted }.map { subject in
                let (verdict, note) = verdict(on: subject)
                let last = notes.last { $0.isNear(subject) && $0.at < subject.at }
                let line = Judged(at: now, subject, verdict, note: note, later: last.flatMap { last in note.map { $0.at < last.at } == true ? last : nil })
                judged.append(line)
                return line
            }
        }

        private func verdict(on subject: Judged.Subject) -> (Verdict, Note?) {
            switch subject {
            case .merge(let merge, _, _, _): verdict(on: merge)
            case .act(let act): verdict(on: act)
            }
        }

        /// See OwnActs.tla. An answer to a question that names the act counts
        /// however old it is, any other word since `act.since` only.
        private func verdict(on act: Act) -> (Verdict, Note?) {
            let before = notes.filter { $0.at <= act.at }
            let answers = before.filter { !$0.names(of: act).isEmpty }
            let (yeses, no) = (answers.filter { $0.word == .yes }, answers.last { $0.word == .no })
            let since = since(of: act)
            let words = before.filter { note in
                note.place != nil && (note.at >= (since ?? -.infinity) - Self.clockSlack || !note.names(of: act).isEmpty)
            }
            let open = words.filter { !isSpent($0, for: act) }
            if let yes = yeses.last(where: { $0.at <= act.decidedAt && !isSpent($0, for: act) }), no.map({ $0.at < yes.at }) != false {
                let stop = before.last { $0.isBareNo && !$0.isAboutAMerge && $0.isNear(act) && $0.at > yes.at }
                return stop.map { (.unclear, $0) } ?? (.agreed, yes)
            }
            if let no, yeses.last.map({ $0.at < no.at }) != false {
                let isRecent = since.map { no.at >= $0 - Self.clockSlack } == true
                // The user may have changed their mind since an old one.
                if isRecent || !open.contains(where: { $0.at > no.at && $0.isNear(act) }) { return (.refused, no) }
            }
            if let word = open.last(where: { $0.isNear(act) }) ?? open.last { return (.unclear, word) }
            // Nirux doesn't know since when a word counts, or may have missed one.
            guard let since, let isWholeSince, isWholeSince <= since else { return (.unclear, nil) }
            return words.last.map { (.reused, $0) } ?? (.none, nil)
        }

        /// `act.since`, or the call that started the task it cleans up: a task may have waited.
        private func since(of act: Act) -> TimeInterval? {
            let started = acts.filter { act.kind == .cleanup && $0.kind == .start && $0.workspaceID == act.workspaceID }.map(\.decidedAt)
            return act.since.map { started.reduce($0, min) }
        }

        /// Another took this yes: one of the same name, when it names `act`.
        private func isSpent(_ yes: Note, for act: Act) -> Bool {
            let names = yes.names(of: act)
            return judged.contains { other in
                guard other.verdict == .agreed, other.note?.at == yes.at else { return false }
                guard !names.isEmpty, case .act(let taker) = other.subject else { return names.isEmpty }
                return !names.isDisjoint(with: yes.names(of: taker))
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

    /// The tasks a question asks to start or clean up, by title or branch, or
    /// pull request for a cleanup, as `repository` completes it. Nil when it
    /// asks anything else.
    public static func actsAsked(in question: String, repository: String?) -> NamedActs? {
        AgreementPhrases.actsAsked(in: question, repository: repository)
    }

    /// The pull requests a question asks to merge: `#12`, `owner/name#12` or
    /// a link. Empty when it asks anything else.
    public static func mergesAsked(in question: String) -> [(repository: String?, number: Int)] {
        AgreementPhrases.mergesAsked(in: question)
    }

    /// Whether a message of the user's gives its agent full autonomy: it opens a card, and gives nothing.
    public static func saysFullAutonomy(_ message: String) -> Bool { AutonomyPhrases.areSaid(in: message) }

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
