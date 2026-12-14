import Foundation

// A person writes the promise and signs its proofs; the Lead proposes; an agent only notes what its session
// learned; Nirux records what it reads, and nothing else says a task is built or delivered. A refused change
// leaves the task as it was.
extension ProductTask {
    public enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        case exists(String)
        case noTask(String)
        case noCriterion(String)
        case takenCriterion(String)
        case noText
        /// A fact: nobody attests it.
        case readByNirux(String)
        case notASession(String)
        case afterItself
        case notAllowed(Change)

        public var description: String {
            switch self {
            case .exists(let id): "The feature \(id) already has its product task."
            case .noTask(let id): "The feature \(id) has no product task."
            case .noCriterion(let id): "No criterion \(id)."
            case .takenCriterion(let id): "The task already has a criterion \(id)."
            case .noText: "A criterion says what proves the task."
            case .readByNirux(let id): "Nirux reads \(id) itself."
            case .notASession(let workspaceID): "Workspace \(workspaceID) isn't one of the task's sessions."
            case .afterItself: "A product task can't come after itself."
            case .notAllowed(.created), .notAllowed(.brief), .notAllowed(.criterion): "An agent proposes through the Lead."
            case .notAllowed(.taken): "Only a person takes a brief."
            case .notAllowed(.attested), .notAllowed(.refuted): "Only a person attests a proof."
            case .notAllowed(.reopened): "Only a person reopens a product task."
            case .notAllowed(.dropped): "Only a person drops a product task."
            case .notAllowed(.after): "Only the user says what a product task comes after."
            case .notAllowed(.note): "An agent notes what its own session learned, nothing else."
            case .notAllowed(.session), .notAllowed(.pullRequest), .notAllowed(.fact), .notAllowed(.again), .notAllowed(.delivered):
                "Nirux records what it reads itself."
            }
        }
    }

    /// A new task: the user's own, or a brief the Lead proposes until the user takes it.
    public init(id: String, by author: Author, at time: TimeInterval) throws {
        self.init(id: id)
        try record(.created, by: author, at: time)
    }

    /// Adds a change at the end of the journal, when it is its author's to make and fits the task.
    public mutating func record(_ change: Change, by author: Author, at time: TimeInterval) throws {
        guard Self.may(author, change) else { throw Refusal.notAllowed(change) }
        guard events.isEmpty == (change == .created) else { throw events.isEmpty ? Refusal.noTask(id) : Refusal.exists(id) }
        switch change {
        case .criterion(let criterion, let text, _):
            guard !criteria.contains(where: { $0.id == criterion }) else { throw Refusal.takenCriterion(criterion) }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Refusal.noText }
        case .attested(let criterion, _), .refuted(let criterion, _):
            guard let asked = criteria.first(where: { $0.id == criterion }) else { throw Refusal.noCriterion(criterion) }
            guard asked.means == .attestation else { throw Refusal.readByNirux(criterion) }
        case .after(let task):
            guard task != id else { throw Refusal.afterItself }
        case .note(_, let workspaceID?):
            guard sessions.contains(workspaceID) else { throw Refusal.notASession(workspaceID) }
        default: break
        }
        apply(Event(time: time, by: author, change: change))
    }

    private static func may(_ author: Author, _ change: Change) -> Bool {
        switch change {
        case .created, .brief, .criterion: author == .user || author == .lead
        case .taken, .attested, .refuted, .reopened, .dropped, .after: author == .user
        case .note(_, let workspaceID): workspaceID == nil ? author == .user || author == .lead || author == .nirux : author == .agent
        case .session, .pullRequest, .fact, .again, .delivered: false
        }
    }

    /// Records what `evidence` changes: a session or a pull request seen for the first time, a pull request's end, a
    /// fact that turned, a proof older than the code a nightly carries, the delivery once every criterion holds.
    public mutating func settle(_ evidence: Evidence, at time: TimeInterval) {
        guard !events.isEmpty else { return }
        for session in evidence.sessions where !sessions.contains(session.workspaceID) {
            note(.session(workspaceID: session.workspaceID, title: session.title), at: time)
        }
        for read in evidence.pullRequests {
            let known = pullRequests.first { $0.number == read.number }
            guard known == nil || known?.mergedAt == nil && known?.outcome != read.state.outcome else { continue }
            note(.pullRequest(number: read.number, url: read.url, outcome: read.state.outcome), at: time)
        }
        let isBuilt = isBuilt(evidence), isCarried = isCarried(evidence)
        for criterion in criteria {
            switch criterion.means {
            case .merged where isBuilt != criterion.holds: note(.fact(criterion: criterion.id, holds: isBuilt), at: time)
            case .nightly where isCarried != criterion.holds: note(.fact(criterion: criterion.id, holds: isCarried), at: time)
            case .attestation:
                guard isCarried, let proof = criterion.proof, let merge = lastMerge, merge > proof.time else { continue }
                note(.again(criterion: criterion.id), at: time)
            default: continue
            }
        }
        if isProven, deliveredAt == nil, !isDropped { note(.delivered, at: time) }
    }

    private mutating func note(_ change: Change, at time: TimeInterval) {
        apply(Event(time: time, by: .nirux, change: change))
    }
}
