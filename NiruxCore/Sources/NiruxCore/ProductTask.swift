import Foundation

/// A product task (docs/design/product-tasks.md): a promise and what proves it kept, carried by a feature of the
/// plan. The task is its journal: every change is an event added at its end, by `record` for the user, the Lead or
/// an agent, by `settle` for what Nirux reads, and what the task says of itself is read from them in order. Nobody
/// sets a status.
public struct ProductTask: Hashable, Sendable, Identifiable {
    public typealias Author = TaskThread.Author

    /// Its feature's id in the plan.
    public let id: String
    public internal(set) var events: [Event] = []

    public internal(set) var brief = ""
    public internal(set) var criteria: [Criterion] = []
    /// The tasks that worked on it, first seen first; a closed one stays.
    public internal(set) var sessions: [Session] = []
    public internal(set) var pullRequests: [PullRequest] = []
    /// False for a brief the Lead proposed, until the user takes it or writes in it.
    public internal(set) var isTaken = false
    public internal(set) var isDropped = false
    /// Set only while the task has its brief and every criterion holds.
    var deliveredAt: TimeInterval?
    /// The product task it comes after.
    public internal(set) var after: String?
    /// Its journal holds a change a later build wrote: this build leaves the task alone.
    public internal(set) var isNewer = false

    /// The task as its journal tells it; nil when the journal starts with another line than its creation or a later
    /// build's.
    public init?(id: String, events: [Event]) {
        guard let first = events.first?.change, first == .created || first == .unread else { return nil }
        self.id = id
        for event in events { apply(event) }
    }

    public struct Event: Codable, Hashable, Sendable {
        public var time: TimeInterval
        public var by: Author
        public var change: Change

        enum CodingKeys: String, CodingKey {
            case time = "t", by, change
        }
    }

    public enum Change: Codable, Hashable, Sendable {
        case created
        case brief(text: String)
        case criterion(id: String, text: String, means: Criterion.Means)
        case taken
        /// Seen for the first time, or its pull request is.
        case session(workspaceID: String, title: String, pullRequest: String?)
        /// Seen for the first time, or its standing changed.
        case pullRequest(number: Int, url: String, standing: PullRequest.Standing)
        case fact(criterion: String, holds: Bool)
        case attested(criterion: String, witness: Witness)
        case refuted(criterion: String, witness: Witness)
        /// Code merged after the attestation: it is asked again.
        case again(criterion: String)
        case delivered
        /// Work started again on a delivered task.
        case resumed
        /// A dropped task comes back with its proofs; a delivered one has every attestation asked again.
        case reopened(why: String)
        case dropped(why: String)
        case after(task: String?)
        case note(text: String)
        /// What the session of `workspaceID` learned, from its agent.
        case learned(workspaceID: String, text: String)
        /// A change a later build wrote.
        case unread
    }

    public struct Session: Hashable, Sendable {
        public let workspaceID: String
        /// Its pull request's URL, kept once read.
        public internal(set) var pullRequest: String?
    }

    public struct Criterion: Hashable, Sendable, Identifiable {
        public enum Means: String, Codable, Sendable {
            /// A person says what they saw.
            case attestation
            /// Nirux reads it: the task's sessions are over and a pull request of theirs is on main.
            case merged
            /// Nirux reads it: a nightly carries all they merged.
            case nightly
        }

        public let id: String
        public let text: String
        public let means: Means
        public internal(set) var proof: Proof?

        public var holds: Bool { proof?.holds == true }
    }

    public enum Proof: Hashable, Sendable {
        /// Nirux read the fact.
        case read(at: TimeInterval)
        case attested(Witness, at: TimeInterval)
        case refuted(Witness, at: TimeInterval)

        public var holds: Bool {
            if case .refuted = self { false } else { true }
        }

        public var time: TimeInterval {
            switch self {
            case .read(let time), .attested(_, let time), .refuted(_, let time): time
            }
        }
    }

    /// What a person saw, and on what.
    public struct Witness: Codable, Hashable, Sendable {
        public var build: String
        public var device: String
        public var note: String

        public init(build: String, device: String, note: String) {
            self.build = build
            self.device = device
            self.note = note
        }
    }

    public struct PullRequest: Hashable, Sendable {
        public enum Standing: String, Codable, Sendable {
            case open, closed, merged
            /// A nightly carries it; of a repository that ships none, as soon as merged.
            case carried
        }

        public let number: Int
        /// What tells it from the others: a space has several repositories.
        public let url: String
        public internal(set) var standing: Standing
        /// When Nirux saw it merged, on this Mac's clock like the proofs.
        public internal(set) var mergedAt: TimeInterval?

        /// A merge is final: nothing but a nightly follows it.
        func takes(_ next: Standing) -> Bool {
            switch standing {
            case .open, .closed: next != standing
            case .merged: next == .carried
            case .carried: false
            }
        }
    }

    /// It says what is promised and what proves it, and the user took it.
    public var hasBrief: Bool { isTaken && !brief.isEmpty && !criteria.isEmpty }

    var isProven: Bool { hasBrief && criteria.allSatisfy(\.holds) }

    mutating func apply(_ event: Event) {
        events.append(event)
        switch event.change {
        case .created, .taken: break
        case .brief(let text): brief = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .criterion(let id, let text, let means):
            if !criteria.contains(where: { $0.id == id }) { criteria.append(Criterion(id: id, text: text, means: means)) }
        case .session(let workspaceID, _, let pullRequest):
            let index = sessions.firstIndex { $0.workspaceID == workspaceID } ?? sessions.endIndex
            if index == sessions.endIndex { sessions.append(Session(workspaceID: workspaceID)) }
            sessions[index].pullRequest = pullRequest
        case .pullRequest(let number, let url, let standing):
            let index = pullRequests.firstIndex { $0.url == url } ?? pullRequests.endIndex
            if index == pullRequests.endIndex { pullRequests.append(PullRequest(number: number, url: url, standing: .open)) }
            guard pullRequests[index].takes(standing) else { break }
            pullRequests[index].standing = standing
            if standing == .merged || standing == .carried { pullRequests[index].mergedAt = pullRequests[index].mergedAt ?? event.time }
        case .fact(let id, let holds): prove(id, holds ? .read(at: event.time) : nil)
        case .attested(let id, let witness): prove(id, .attested(witness, at: event.time))
        case .refuted(let id, let witness): prove(id, .refuted(witness, at: event.time))
        case .again(let id): prove(id, nil)
        case .delivered: deliveredAt = event.time
        case .resumed: deliveredAt = nil
        case .reopened:
            if !isDropped {
                for index in criteria.indices where criteria[index].means == .attestation { criteria[index].proof = nil }
            }
            isDropped = false
        case .dropped: isDropped = true
        case .after(let task): after = task
        case .note, .learned: break
        case .unread: isNewer = true
        }
        if event.by == .user, event.change.writesBrief { isTaken = true }
        if !isProven { deliveredAt = nil }
    }

    private mutating func prove(_ id: String, _ proof: Proof?) {
        guard let index = criteria.firstIndex(where: { $0.id == id }) else { return }
        criteria[index].proof = proof
    }
}

extension ProductTask.Change {
    /// The user's own makes the brief theirs.
    var writesBrief: Bool {
        switch self {
        case .created, .taken, .brief, .criterion: true
        default: false
        }
    }
}

extension ProductTask.Event {
    /// Any line that is an object. One this build wouldn't have written (a change, an author or a time it can't
    /// read, a change that isn't its author's) is `unread`, so a later build's line is never skipped like one a
    /// crash cut.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let time = try? container.decode(TimeInterval.self, forKey: .time)
        let author = try? container.decode(ProductTask.Author.self, forKey: .by)
        let change = try? container.decode(ProductTask.Change.self, forKey: .change)
        guard let time, let author, let change, ProductTask.writes(author, change) else {
            self.init(time: time ?? 0, by: author ?? .nirux, change: .unread)
            return
        }
        self.init(time: time, by: author, change: change)
    }
}
