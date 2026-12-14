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
    public internal(set) var sessions: [String] = []
    public internal(set) var pullRequests: [PullRequest] = []
    /// False for a brief the Lead proposed, until the user takes it.
    public internal(set) var isTaken = false
    public internal(set) var isDropped = false
    /// Set only while every criterion holds.
    public internal(set) var deliveredAt: TimeInterval?
    /// The product task it comes after.
    public internal(set) var after: String?

    /// The task as its journal tells it.
    public init(id: String, events: [Event] = []) {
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
        case session(workspaceID: String, title: String)
        /// Seen for the first time, or ended.
        case pullRequest(number: Int, url: String, outcome: PullRequest.Outcome?)
        case fact(criterion: String, holds: Bool)
        case attested(criterion: String, witness: Witness)
        case refuted(criterion: String, witness: Witness)
        /// A nightly carries code merged after the proof: it is asked again.
        case again(criterion: String)
        case delivered
        /// Every attestation is asked again.
        case reopened(why: String)
        case dropped(why: String)
        case after(task: String?)
        /// What a session learned, with its workspace, or a word from the user, the Lead or Nirux.
        case note(text: String, workspaceID: String?)
    }

    public struct Criterion: Hashable, Sendable, Identifiable {
        /// How it is proven. Open: a means a later build adds is kept, and never holds here.
        public struct Means: RawRepresentable, Codable, Hashable, Sendable {
            public let rawValue: String
            public init(rawValue: String) { self.rawValue = rawValue }

            /// A person says what they saw.
            public static let attestation = Means(rawValue: "attestation")
            /// Nirux reads it: the task's sessions are over and their pull requests on main.
            public static let merged = Means(rawValue: "merged")
            /// Nirux reads it: a nightly carries them.
            public static let nightly = Means(rawValue: "nightly")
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
        public enum Outcome: Codable, Hashable, Sendable {
            case merged(at: TimeInterval)
            /// Closed without a merge: it counts no more.
            case closed
        }

        public let number: Int
        public let url: String
        public internal(set) var outcome: Outcome?

        public var mergedAt: TimeInterval? {
            if case .merged(let time) = outcome { time } else { nil }
        }
    }

    var isProven: Bool { !criteria.isEmpty && criteria.allSatisfy(\.holds) }

    mutating func apply(_ event: Event) {
        events.append(event)
        switch event.change {
        case .created: isTaken = event.by == .user
        case .brief(let text): brief = text
        case .criterion(let id, let text, let means): criteria.append(Criterion(id: id, text: text, means: means))
        case .taken: isTaken = true
        case .session(let workspaceID, _):
            if !sessions.contains(workspaceID) { sessions.append(workspaceID) }
        case .pullRequest(let number, let url, let outcome):
            if let index = pullRequests.firstIndex(where: { $0.number == number }) {
                pullRequests[index].outcome = outcome
            } else {
                pullRequests.append(PullRequest(number: number, url: url, outcome: outcome))
            }
        case .fact(let id, let holds): prove(id, holds ? .read(at: event.time) : nil)
        case .attested(let id, let witness): prove(id, .attested(witness, at: event.time))
        case .refuted(let id, let witness): prove(id, .refuted(witness, at: event.time))
        case .again(let id): prove(id, nil)
        case .delivered: deliveredAt = event.time
        case .reopened:
            isDropped = false
            for index in criteria.indices where criteria[index].means == .attestation { criteria[index].proof = nil }
        case .dropped: isDropped = true
        case .after(let task): after = task
        case .note: break
        }
        if !isProven { deliveredAt = nil }
    }

    private mutating func prove(_ id: String, _ proof: Proof?) {
        guard let index = criteria.firstIndex(where: { $0.id == id }) else { return }
        criteria[index].proof = proof
    }
}
