import Foundation

// A person writes the promise and signs its proofs; the Lead proposes a brief until the user takes it; an agent only
// says what its session learned; Nirux records what it reads, and nothing else says a task is built or delivered. A
// refused change leaves the task as it was.
extension ProductTask {
    public enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        case exists(String)
        case newer
        case noCriterion(String)
        case takenCriterion(String)
        case noText
        /// A fact: nobody attests it.
        case readByNirux(String)
        case notASession(String)
        case afterItself
        /// The Lead's change, to a brief the user took.
        case taken
        case notClosed
        case nothingToAskAgain
        case notAllowed(Change)

        public var description: String {
            switch self {
            case .exists(let id): "The feature \(id) already has its product task."
            case .newer: "A newer Nirux keeps this product task: update Nirux to change it."
            case .noCriterion(let id): "No criterion \(id)."
            case .takenCriterion(let id): "The task already has a criterion \(id)."
            case .noText: "A criterion says what proves the task."
            case .readByNirux(let id): "Nirux reads \(id) itself."
            case .notASession(let workspaceID): "Workspace \(workspaceID) isn't one of the task's sessions."
            case .afterItself: "A product task can't come after itself."
            case .taken: "The user took this brief: the Lead says the rest in a note."
            case .notClosed: "Only a dropped or a delivered task reopens."
            case .nothingToAskAgain: "Reopening asks the attestations again, and this task has none: add a criterion that says what is missing."
            case .notAllowed(.created), .notAllowed(.brief), .notAllowed(.criterion): "An agent proposes through the Lead."
            case .notAllowed(.taken): "Only a person takes a brief."
            case .notAllowed(.attested), .notAllowed(.refuted): "Only a person attests a proof."
            case .notAllowed(.reopened): "Only a person reopens a product task."
            case .notAllowed(.dropped): "Only a person drops a product task."
            case .notAllowed(.after): "Only the user says what a product task comes after."
            case .notAllowed(.note): "An agent says what its session learned, nothing else."
            case .notAllowed(.learned): "Only a session's agent says what it learned."
            case .notAllowed: "Nirux records what it reads itself."
            }
        }
    }

    /// A new task: the user's own, or a brief the Lead proposes until the user takes it.
    public init(id: String, by author: Author, at time: TimeInterval) throws {
        guard Self.may(author, .created) else { throw Refusal.notAllowed(.created) }
        self.id = id
        apply(Event(time: time, by: author, change: .created))
    }

    /// Adds a change at the end of the journal, when it is its author's to make and fits the task.
    public mutating func record(_ change: Change, by author: Author, at time: TimeInterval) throws {
        guard Self.may(author, change) else { throw Refusal.notAllowed(change) }
        guard !isNewer else { throw Refusal.newer }
        switch change {
        case .created: throw Refusal.exists(id)
        case .brief where author == .lead && isTaken: throw Refusal.taken
        case .criterion(let criterion, let text, _):
            guard author == .user || !isTaken else { throw Refusal.taken }
            guard !criteria.contains(where: { $0.id == criterion }) else { throw Refusal.takenCriterion(criterion) }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Refusal.noText }
        case .attested(let criterion, _), .refuted(let criterion, _):
            guard let asked = criteria.first(where: { $0.id == criterion }) else { throw Refusal.noCriterion(criterion) }
            guard asked.means == .attestation else { throw Refusal.readByNirux(criterion) }
        case .reopened:
            guard isDropped || deliveredAt != nil else { throw Refusal.notClosed }
            guard isDropped || criteria.contains(where: { $0.means == .attestation }) else { throw Refusal.nothingToAskAgain }
        case .after(let task):
            guard task != id else { throw Refusal.afterItself }
        case .learned(let workspaceID, _):
            guard sessions.contains(where: { $0.workspaceID == workspaceID }) else { throw Refusal.notASession(workspaceID) }
        default: break
        }
        apply(Event(time: time, by: author, change: change))
    }

    /// A line this build writes: `record`'s by its author, `settle`'s by Nirux.
    static func writes(_ author: Author, _ change: Change) -> Bool {
        switch change {
        case .session, .pullRequest, .fact, .again, .delivered, .resumed: author == .nirux
        default: may(author, change)
        }
    }

    private static func may(_ author: Author, _ change: Change) -> Bool {
        switch change {
        case .created, .brief, .criterion: author == .user || author == .lead
        case .taken, .attested, .refuted, .reopened, .dropped, .after: author == .user
        case .note: author == .user || author == .lead || author == .nirux
        case .learned: author == .agent
        case .session, .pullRequest, .fact, .again, .delivered, .resumed, .unread: false
        }
    }

    /// Records what `evidence` changes and says how the task reads then, so a row asks for nothing the journal doesn't
    /// hold. A session, its pull request, a pull request's new standing; then, when the evidence says of each session
    /// whether it is open or closed: a fact that turned, an attestation older than the code, new work on a delivered
    /// task, the delivery once the task is proven, its work stopped and its row can say so.
    @discardableResult
    public mutating func settle(_ evidence: Evidence, at time: TimeInterval) -> Reading {
        guard !isNewer else { return reading(evidence) }
        for live in evidence.sessions {
            let known = sessions.first { $0.workspaceID == live.workspaceID }
            guard known == nil || live.pullRequest != nil && known?.pullRequest != live.pullRequest else { continue }
            note(.session(workspaceID: live.workspaceID, title: live.title, pullRequest: live.pullRequest), at: time)
        }
        for read in evidence.pullRequests where pullRequests.first(where: { $0.url == read.url })?.takes(read.state.standing) ?? true {
            note(.pullRequest(number: read.number, url: read.url, standing: read.state.standing), at: time)
        }
        guard evidence.covers(sessions) else { return reading(evidence) }
        let isBuilt = isBuilt(evidence)
        for criterion in criteria where criterion.means != .attestation {
            let holds = isBuilt && (criterion.means == .merged ? lastMerge != nil : isCarried)
            if holds != criterion.holds { note(.fact(criterion: criterion.id, holds: holds), at: time) }
        }
        if let lastMerge, criteria.allSatisfy({ $0.means == .attestation || $0.holds }) {
            for criterion in criteria where criterion.means == .attestation && criterion.proof.map({ $0.time < lastMerge }) == true {
                note(.again(criterion: criterion.id), at: time)
            }
        }
        let hasStopped = sessions.isEmpty || isBuilt
        if deliveredAt != nil, !hasStopped { note(.resumed, at: time) }
        let isQuiet = evidence.sessions.allSatisfy { $0.state == .idle }
        if isProven, deliveredAt == nil, !isDropped, hasStopped, isQuiet { note(.delivered, at: time) }
        return reading(evidence)
    }

    private mutating func note(_ change: Change, at time: TimeInterval) {
        apply(Event(time: time, by: .nirux, change: change))
    }
}
