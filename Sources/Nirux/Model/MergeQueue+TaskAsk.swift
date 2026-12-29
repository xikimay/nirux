import Foundation

// MARK: - A pull request its own task queues (queue_pull_request)

extension MergeQueue {
    /// Kept on disk until the pull request lands or leaves: its agent hears of
    /// it after a relaunch too.
    struct TaskAsk: Codable, Equatable, Sendable {
        enum Stage: String, Codable, Sendable {
            /// Nirux queues it by itself, as the space allows.
            case due
            /// For the user's or the Lead's Start.
            case proposed
            /// A queue has it.
            case queued
        }

        enum Outcome: Equatable, Sendable {
            case merged
            /// Its train goes on, or ended, without it.
            case left(StopReason.Kind)
            /// Its queue stopped, for no reason of its own: it stays in the list.
            case stopped(StopReason.Kind)
            /// Read again before its train, it can't ride.
            case refused
            /// Closed, or taken out of the list by the user.
            case removed
        }

        let number: Int
        let workspaceID: String
        let agentUUID: String
        let askedAt: TimeInterval
        var stage: Stage

        /// Tasks that end close together share a train: an idle queue starts
        /// this long after the last ask, or after the first at the latest.
        static let quiet: TimeInterval = 10 * 60
        static let longestWait: TimeInterval = 30 * 60

        static func departure(of asks: [Self]) -> TimeInterval? {
            guard let first = asks.map(\.askedAt).min(), let last = asks.map(\.askedAt).max() else { return nil }
            return min(last + quiet, first + longestWait)
        }

        static func load(from url: URL) -> [Self] {
            RegularFileRead.read(url, maxBytes: SavedQueue.maxFileBytes).contents
                .flatMap { try? JSONDecoder().decode([Self].self, from: $0) } ?? []
        }

        static func save(_ asks: [Self], to url: URL) {
            do {
                try PrivateFileWrite.write(JSONEncoder().encode(asks), to: url)
            } catch {
                NiruxDebugLog.log("MergeQueue: could not save \(url.path): \(error)")
            }
        }
    }
}

extension MergeQueue.StopReason.Kind {
    /// The pull request's own to fix, not the queue's.
    var isOfPullRequest: Bool {
        switch self {
        case .notMergeable, .changed, .conflict, .dependency, .agentBusy, .local, .update, .checks: true
        case .user, .interrupted, .dryRun, .setup, .github, .merge, .postMerge, .train, .runner, .checksUnfinished: false
        }
    }
}

extension MergeQueue.SavedQueue {
    /// What became of a pull request this queue was given, nil while it has it.
    func outcome(of number: Int) -> MergeQueue.TaskAsk.Outcome? {
        guard let entry = entries.last(where: { $0.number == number }) else { return .removed }
        switch entry.step {
        case .done: return .merged
        case .stopped(let reason) where isRunning || reason.kind.isOfPullRequest: return .left(reason.kind)
        default: return isRunning ? nil : .stopped(stopReason?.kind ?? .interrupted)
        }
    }
}

extension MergeQueue.TaskAsk {
    /// The line its agent gets; nil for a stop a person asked for. Nirux's own
    /// words only: a reason's message can carry GitHub's.
    func line(on outcome: Outcome, repository: String, isDryRun: Bool) -> String? {
        let pullRequest = "#\(number) of \(repository)"
        let again = "call queue_pull_request again and end your turn."
        switch outcome {
        case .merged:
            return isDryRun ? "\(pullRequest) went through a dry run of the merge queue: nothing was merged."
                : "\(pullRequest) is merged: nothing more to do for it."
        case .left(let kind):
            let next = switch kind {
            case .agentBusy: "you were still working when it was due. Now " + again
            case .conflict: "it conflicts with what the queue merges. Merge the base branch into yours once that landed, push, then " + again
            case .checks: "a check is red with it, and ci_status has which. Push a fix, then " + again
            case .dependency: "it holds another open pull request’s commits. Once that one is merged, " + again
            default: "its branch changed or isn’t ready to merge. Commit and push what is left, then " + again
            }
            return "\(pullRequest) left the merge queue (\(kind.rawValue)): \(next)"
        case .stopped(.user), .stopped(.interrupted):
            return nil
        case .stopped(let kind):
            return "The merge queue of \(repository) stopped (\(kind.rawValue)) before #\(number) merged. It is no fault of your branch: change "
                + "and queue nothing. #\(number) stays in the list, and a line comes when it is merged."
        case .refused:
            return "\(pullRequest) can’t ride the next train as it is: call queue_pull_request again, its answer says why."
        case .removed:
            return "\(pullRequest) isn’t in the merge queue’s list any more: it was closed, or the user took it out. Queue it again only "
                + "if they ask."
        }
    }
}
