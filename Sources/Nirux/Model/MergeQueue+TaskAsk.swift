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
            /// As `stopped`, for want of what allowed its merge.
            case withheld
            /// Read again before its train, it couldn't join; why, for its code review.
            case refused(String?)
            /// Merged or closed outside the queue.
            case closed
            /// Taken out of the list by the user.
            case removed
            /// The user said no to its merge.
            case declined
        }

        let number: Int
        let workspaceID: String
        var agentUUID: String
        let askedAt: TimeInterval
        var stage: Stage
        /// What its agent said yes to; nil in a file from before Nirux kept it.
        var head: String?
        /// Who gave it to the queue that has it: the user, the Lead, or
        /// Nirux for the task.
        var queuedBy: MergeQueue.NextList.Author?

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

extension MergeQueue {
    /// Why no code review counts yet for a pull request Nirux queues for its
    /// task: one must have run to its end on the head that merges. The user's
    /// and the Lead's starts ask for one on the branch only (`missingReviews`).
    static func reviewGap(branch: String, head: String, tasks: [ReviewTask]) -> String? {
        let runs = tasks.compactMap { $0.runs[.codeReview] }
        guard !runs.contains(where: { $0.finishedHeads?.contains(head) == true }) else { return nil }
        let last = runs.filter { $0.counts(onBranch: branch) }.max { $0.at < $1.at }
        let short = Engine.short(head)
        guard !tasks.contains(where: { ReviewBadges(runs: $0.runs, head: head).isFresh(.codeReview) }) else {
            return "Nirux saw no end of the code review of its head \(short): wait for it if it still runs, run /code-review again if it was cut "
                + "short. If it ended with nothing left to fix, the Lead can record it with its commit (record_review)."
        }
        let why = last.map { "its code review ran on \(Engine.short($0.head)), and its head is now \(short): run /code-review again there." }
            ?? "no code review ran on its branch: run /code-review on its head \(short)."
        return why + " Nirux doesn’t see Codex’s own: the Lead can record one with nothing left to fix, with its commit (record_review)."
    }
}

extension MergeQueue.StopReason {
    /// The pull request's own to fix, not the queue's.
    var isOfPullRequest: Bool {
        switch kind {
        case .checks: !isChecksTimeout
        case .notMergeable, .changed, .conflict, .dependency, .agentBusy, .local, .update: true
        case .user, .interrupted, .dryRun, .setup, .github, .merge, .postMerge, .train, .runner, .checksUnfinished: false
        }
    }
}

extension MergeQueue.SavedQueue {
    private var redCount: Int {
        entries.filter { if case .stopped(let reason) = $0.step { reason.kind == .checks } else { false } }.count
    }

    /// It stopped on one pull request, for a reason of its own: the one it
    /// stopped on, or the only one whose train failed its checks.
    private var isStoppedByOnePullRequest: Bool {
        guard let reason = stopReason, reason.isOfPullRequest else { return false }
        return current != nil || (reason.kind == .checks && redCount == 1)
    }

    /// Several failed alone and none landed: the base itself may fail.
    private var isBaseSuspect: Bool { redCount > 1 && !entries.contains { $0.step == .done } }

    /// Stopped by a person, by Nirux quitting, or on what only a person can
    /// judge: no train starts by itself after it.
    var needsAPerson: Bool { status == .stopped && (leftStrayTrain || !isStoppedByOnePullRequest || isBaseSuspect) }

    /// What became of a pull request this queue was given, nil while it has it.
    func outcome(of number: Int) -> MergeQueue.TaskAsk.Outcome? {
        guard let entry = entries.last(where: { $0.number == number }) else { return .stopped(.interrupted) }
        // Its nightly may still run, or have failed: it is on the base.
        if entry.step == .done || entry.mergeCommit != nil { return .merged }
        guard case .stopped(let reason) = entry.step, reason.isOfPullRequest, reason != stopReason || isStoppedByOnePullRequest else {
            guard !isRunning else { return nil }
            return stopReason?.isWithheld == true ? .withheld : .stopped(stopReason?.kind ?? .interrupted)
        }
        // A train that turns red takes back those one of its riders kept out.
        return isRunning && [.conflict, .dependency].contains(reason.kind) ? nil : .left(reason.kind)
    }
}

extension MergeQueue.Engine {
    /// It rides, landed, or waits for a later train at `head`: nothing to
    /// confirm again. One pushed since would leave its train.
    func keeps(_ number: Int, at head: String?) -> Bool {
        holds(number) || entries.contains { $0.number == number && $0.step == .waiting && $0.confirmedHead == head }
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
            case .agentBusy: "an agent in its folder was still working when it was due. Now " + again
            case .conflict: "it conflicts with what the queue merges. Merge the base branch into yours once that landed, push, then " + again
            case .checks: "a check failed with it merged into the base branch, even if its own run is green. If your change is the "
                + "cause, push a fix, then " + again + " If not, say so and queue nothing."
            case .notMergeable: "it is closed, a draft or no longer into the base branch. If someone closed it, leave it closed and queue "
                + "nothing; else put that right, then " + again
            case .dependency: "it holds another open pull request’s commits. Once that one is merged, " + again
            default: "its branch changed or isn’t ready to merge. Commit and push what is left, then " + again
            }
            return "\(pullRequest) left the merge queue (\(kind.rawValue)): \(next)"
        case .stopped(.user), .stopped(.interrupted):
            return nil
        case .withheld:
            return "The merge queue of \(repository) stopped before #\(number) merged: what the user had allowed it with doesn’t count any more. "
                + "Change and queue nothing: #\(number) stays in the list, for them to start, and a line comes when it is merged."
        case .stopped(let kind):
            return "The merge queue of \(repository) stopped (\(kind.rawValue)) before #\(number) merged. It is no fault of your branch: change "
                + "and queue nothing. #\(number) stays in the list, and a line comes when it is merged."
        case .refused(let why):
            return why.map { "\(pullRequest) couldn’t join the train: \($0) Once nothing is left to fix, " + again }
                ?? "\(pullRequest) couldn’t join the train as it is: call queue_pull_request again, its answer says why."
        case .closed:
            return "\(pullRequest) was merged or closed outside the merge queue: nothing more to queue."
        case .removed:
            return "The user took \(pullRequest) out of the merge queue’s list: queue it again only if they ask."
        case .declined:
            return "The user said no to merging \(pullRequest) as it is: queue it again only if they ask, or once you pushed a change."
        }
    }
}
