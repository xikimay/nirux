import Foundation

/// What lets the merge queue merge a pull request (docs/design/agreements.md, "The gate"; Specs/Agreements/Gate.tla).
enum MergePass: Equatable, Sendable {
    /// The user's: on a card, in the sheet, by Resume or in words.
    case yes
    /// The space's, for what the Lead or a task queues without asking: all of them.
    case rights(Set<MergeRight>)
}

extension MergeQueue {
    /// A pull request GitHub is about to be asked to merge.
    struct MergePart: Equatable, Sendable {
        let number: Int
        /// The head confirmed, then the queue's own updates of it: one version.
        let heads: [String]
        let isAskedByTask: Bool
        /// What whoever queued it, or resumed its queue, said allows it.
        let pass: MergePass?
    }

    /// Why GitHub isn't asked for a merge after all.
    struct Withheld: Equatable, Sendable {
        /// The user's last word on these is a no: they leave, and the others go on.
        var refused: Set<Int> = []
        /// Nothing allows some of the others any more: the queue stops.
        var stop: StopReason?
    }
}

extension MergeQueue.StopReason {
    /// To resume, or to start again, once something allows the merge.
    static func withheld(_ message: String) -> Self { Self(kind: .interrupted, message: message, withheld: true) }
}

extension MergeRight {
    var title: String {
        switch self {
        case .leadStartsQueue: "Allow Lead to start the merge queue"
        case .leadSkipsLocalReview: "Allow without local code review"
        case .tasksQueue: "Allow tasks to queue their own pull request"
        }
    }
}
