import Foundation

/// The Project Board's merge queue (docs/design/project-board.md, section 3): it
/// merges a confirmed list of pull requests one at a time, waiting for the
/// required checks before each merge and for the post-merge workflow after
/// it, and stops at the first problem.
///
/// This file holds the pure types. `MergeQueue.Engine` is the state
/// machine; the `gh` client and its parsers are in `MergeQueue+GitHub`
/// and `MergeQueue+Parsing`; `MergeQueueDriver` runs the engine's
/// requests and `MergeQueueController` owns a project's queue.
enum MergeQueue {}

// MARK: - Entries

extension MergeQueue {
    /// A pull request as the user confirmed it at Start.
    struct ConfirmedEntry: Equatable, Sendable {
        let number: Int
        /// The head the confirmation sheet showed: the only one the queue
        /// merges, with the merge commits of its own branch updates on top.
        let head: String
        /// Its head branch, where the local checks look for a worktree.
        let branch: String

        static func problem(in entries: [Self]) -> String? {
            guard Set(entries.map(\.number)).count == entries.count else { return "A pull request is in the list twice." }
            for entry in entries {
                guard entry.number > 0 else { return "#\(entry.number) isn’t a pull request number." }
                guard GitHub.objectID(entry.head) != nil else { return "#\(entry.number) has no confirmed head commit." }
                guard BoardConfig.isValidBranchName(entry.branch) else {
                    return "#\(entry.number)’s branch “\(entry.branch)” isn’t a branch name Nirux reads."
                }
            }
            return nil
        }
    }

    /// Where a pull request is in the queue (section 3.5).
    enum Step: Equatable, Codable, Sendable {
        case waiting
        case preflight
        /// A branch update was sent from this head.
        case updating(from: String)
        case waitingForChecks(String)
        /// A failed required check is being rerun on this head.
        case rerunning(String)
        /// The last checks before the merge, then the merge, of this head.
        case merging(String)
        /// Merged as this commit; the post-merge workflow runs on it.
        case waitingForPostMerge(String)
        /// Its confirmed head is merged into the train, or about to be.
        case inTrain
        case done
        case stopped(StopReason)

        var isActive: Bool {
            switch self {
            case .waiting, .done, .stopped: return false
            default: return true
            }
        }

        /// Merged, or out of its queue.
        var isOver: Bool {
            if case .stopped = self { return true }
            return self == .done
        }
    }

    struct Entry: Equatable, Codable, Sendable {
        let number: Int
        let confirmedHead: String
        var branch: String
        /// The confirmed head, then the head of each of the queue's own
        /// branch updates on top of it.
        var heads: [String]
        var step: Step = .waiting
        /// Branch updates made since Start: at most two.
        var updates = 0
        /// The one rerun of a failed required check was used.
        var hasRerun = false
        /// Its merge commit, once merged.
        var mergeCommit: String?
        /// Merged at another head than the confirmed one: by someone else.
        var isMergedElsewhere: Bool?
        /// GitHub may not give the merge commit of one in a train.
        var hasLanded: Bool { step == .done || mergeCommit != nil && isMergedElsewhere != true }
        /// The user took back their yes: the queue goes on without it.
        var isTakenBack: Bool { step == .stopped(.takenBack) }

        init(_ confirmed: ConfirmedEntry) {
            number = confirmed.number
            confirmedHead = confirmed.head.lowercased()
            branch = confirmed.branch
            heads = [confirmed.head.lowercased()]
        }

        /// "waiting for the nightly of #52".
        func stepDescription(workflow: String?) -> String {
            let pr = "#\(number)"
            switch step {
            case .waiting: return "\(pr) waiting"
            case .preflight: return "checking \(pr)"
            case .updating: return "updating the branch of \(pr)"
            case .waitingForChecks: return "waiting for the checks of \(pr)"
            case .rerunning: return "rerunning the failed checks of \(pr)"
            case .merging: return "merging \(pr)"
            case .waitingForPostMerge:
                return "waiting for the \(GitHub.workflowLabel(workflow)) of \(pr)"
            case .inTrain: return "\(pr) in the train"
            case .done: return "\(pr) merged"
            case .stopped(let reason): return "\(pr) stopped: \(reason.message)"
            }
        }
    }
}

// MARK: - Queue

extension MergeQueue {
    /// The queue's state (section 3.5). The confirmation belongs to the
    /// board (B3): the engine starts from a confirmed list.
    enum Phase: Equatable, Sendable {
        case idle
        case running
        /// A rate limit: reads resume at this time (`systemUptime`).
        case paused(until: TimeInterval)
        /// Stop was pressed while a mutating call ran: it stops once the
        /// call has answered.
        case stopping
        case stopped(StopReason)
        case finished

        /// Running, paused or stopping: holding the repository's lock.
        var isActive: Bool {
            switch self {
            case .running, .paused, .stopping: return true
            case .idle, .stopped, .finished: return false
            }
        }

        var isPaused: Bool {
            if case .paused = self { true } else { false }
        }
    }

    /// Why the queue, or a pull request, stopped. `kind` is for code (the
    /// board offers "Ask Agent to Resolve" on a conflict); `message` is for
    /// the user and the journal.
    struct StopReason: Equatable, Codable, Sendable {
        enum Kind: String, Codable, Sendable {
            case user
            case interrupted
            case dryRun
            /// Start refused: gh, the rate limit, GitHub's merge queue.
            case setup
            /// GitHub didn't answer reads, or refused one.
            case github
            case notMergeable
            case changed
            case conflict
            /// It holds the head of an open pull request that doesn't ride with it.
            case dependency
            case agentBusy
            case local
            case update
            case checks
            case merge
            case postMerge
            /// Composing the train, or landing it.
            case train
            /// GitHub gave the train's jobs no runner: it stays as it is, to resume.
            case runner
            /// The train's required checks were still queued or running at the checks timeout: it stays as it is, to resume.
            case checksUnfinished
        }

        /// One pull request's, while its queue goes on.
        static let takenBack = StopReason(kind: .user, message: "The user took back their yes to it.")

        private static let onTakenBack = ", whose yes the user took back: merging it would merge both."

        /// `number` holds the commits of `taken`.
        static func holdsTakenBack(_ number: Int, _ taken: Int, url: String?) -> StopReason {
            StopReason(kind: .dependency, message: "#\(number) holds the commits of #\(taken)" + onTakenBack, url: url)
        }

        var isOnTakenBack: Bool { kind == .dependency && message.contains(Self.onTakenBack) }

        let kind: Kind
        let message: String
        private let checksTimedOut: Bool?
        private let withheld: Bool?

        /// Nirux's own gate kept a merge back.
        var isWithheld: Bool { withheld == true }

        var isChecksTimeout: Bool {
            // Queues saved before the timeout flag carry only the diagnostic.
            guard kind == .checks else { return false }
            return checksTimedOut ?? (message.hasPrefix("After ") && message.contains("minutes, required checks are still missing or running on "))
        }

        /// A page that shows the problem: two heads compared, a run.
        var url: String?

        /// The same reason, its message followed by `text`.
        func appending(_ text: String?) -> StopReason {
            guard let text else { return self }
            let sentence = message.last.map { ".!?".contains($0) } == true ? message : message + "."
            return saying(sentence + text)
        }

        func saying(_ message: String) -> StopReason {
            StopReason(kind: kind, message: message, url: url, checksTimedOut: checksTimedOut, withheld: withheld)
        }

        /// A token that a gh error echoes never reaches the saved queue.
        init(kind: Kind, message: String, url: String? = nil, checksTimedOut: Bool? = nil, withheld: Bool? = nil) {
            self.kind = kind
            self.message = MergeQueue.redacted(message)
            self.checksTimedOut = checksTimedOut
            self.withheld = withheld
            self.url = url
        }
    }

    /// GitHub tokens (`ghp_…`, `gho_…`, `github_pat_…`) masked.
    static func redacted(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]{20,}"#,
            with: "[token]",
            options: .regularExpression
        )
    }
}

// MARK: - Requests

extension MergeQueue {
    /// What the engine asks the driver to read. A batch of them is read
    /// together, and answered together.
    enum Read: Hashable, Sendable {
        /// `gh auth status`.
        case auth
        /// `gh api rate_limit`, which costs nothing.
        case rateLimit
        /// Whether the base branch requires GitHub's merge queue.
        case baseMergeQueue
        case pullRequest(Int)
        /// Its title and the files it changes: the confirmation sheet's
        /// only; the engine never asks.
        case pullRequestDetails(Int, cadence: Cadence = .standard)
        /// The check runs and commit statuses of a commit.
        case checks(String)
        /// REST `compare/{base}...{head}`: each a branch or a commit.
        case compare(base: String, head: String, includeFiles: Bool = false)
        /// A commit's committer and parents.
        case commit(String)
        /// The post-merge workflow's runs on the base branch, any event.
        case baseRuns
        /// The post-merge workflow's push runs of a merge commit.
        case pushRuns(commit: String)
        /// The branch's local worktrees and the agents in them.
        case local(branch: String, head: String)
        /// A branch's tip.
        case branch(String)
        /// The pull requests from this head branch, newest first.
        case pullRequests(head: String)
        /// The CI triage's verdict on a failed run of a pull request: not a
        /// GitHub read, the driver asks the app.
        case triage(run: Int, pullRequest: Int, checks: [String])
        /// The head of every open pull request, drafts and other bases included.
        case openHeads
        /// gh's account, as the author of a train's merge commits.
        case viewer
        /// A train composed by git on this Mac: not a GitHub read, the driver runs it.
        case composition(CompositionRequest)
        /// The Actions jobs behind these check runs: whether a runner took each.
        case jobs([Int])
        /// Why no failed job of this attempt of a workflow run ran a step, as the CI triage reads it, while it is the latest.
        case neverRan(run: Int, attempt: Int)
    }

    enum ReadResult: Equatable, Sendable {
        case signedIn
        case rateLimit(RateLimit)
        case baseMergeQueue(Bool)
        case pullRequest(PullRequestSnapshot)
        case pullRequestDetails(PullRequestDetails)
        case checks(CommitChecks)
        /// Nil: GitHub doesn't know one of the commits (404).
        case comparison(Comparison?)
        case commit(CommitInfo)
        case runs([GitHub.WorkflowRun])
        case local(LocalState)
        /// Nil: no such branch.
        case branch(String?)
        case pullRequests([PullRequestSnapshot])
        case triage(TriageAnswer)
        case openHeads([Int: String])
        case viewer(Identity)
        case composition(CompositionAnswer)
        /// Those GitHub knows as Actions jobs, by check run.
        case jobs([Int: Job])
        /// The run's latest attempt; no reason: it isn't the one asked of, a job ran a step, or GitHub doesn't say why none did.
        case neverRan(latest: Int, reason: String?)
    }

    /// What the app's CI triage said of a failed run.
    enum TriageAnswer: Equatable, Sendable {
        case verdict(CITriage.Verdict)
        /// It didn't read the run (gh failed, or no answer in time): why.
        case unread(String)
        /// The CI triage is off.
        case off

        /// A verdict only from a run it read: "unsure" otherwise says nothing.
        init(_ outcome: CITriageInvestigation.Outcome) {
            self = outcome.wasRead ? .verdict(outcome.verdict) : .unread("gh couldn’t read it")
        }
    }

    /// Why a batch of reads failed.
    enum ReadFailure: Error, Equatable, Sendable {
        case ghMissing
        /// What gh said, unless it only asked for `gh auth login`.
        case notSignedIn(String?)
        /// The primary rate limit: reads resume at this time (`systemUptime`).
        case rateLimited(resumeAt: TimeInterval)
        case secondaryRateLimit
        /// GitHub answered with an error a retry won't change (a 404, a 422).
        case refused(String)
        /// No answer, a server error, or output Nirux can't read: retried.
        case transient(String)
    }

    enum Mutation: Equatable, Sendable {
        /// `PUT pulls/{n}/update-branch` with `expected_head_sha`.
        case updateBranch(number: Int, expectedHead: String)
        /// `gh run rerun <id> --failed`.
        case rerun(runID: Int)
        /// `gh pr merge <n> --<method> --match-head-commit <sha>`: never GitHub's
        /// auto-merge, which stays armed across a writer's push (probe #978).
        case merge(number: Int, head: String, method: BoardConfig.MergeMethod)
        /// `gh pr merge <n> --disable-auto`.
        case disarmAutoMerge(number: Int)
        /// `git push` of a train composed here, as a new branch: refused when the branch is already there.
        case publishTrain(branch: String, commit: String)
        /// `POST pulls`.
        case openPullRequest(base: String, head: String, title: String, body: String)
        /// `PATCH pulls/{n}` to `closed`: a train's pull request left behind by a stop.
        case closePullRequest(number: Int)
        /// `DELETE git/refs/heads/{name}`: a train's own branch, once it landed or stopped.
        case deleteBranch(name: String)
        /// `POST issues/{n}/labels`.
        case addLabel(number: Int, label: String)
    }

    enum MutationResult: Equatable, Sendable {
        /// gh exited 0.
        case sent
        /// GitHub refused it: its HTTP status when gh says, and its message.
        case refused(status: Int?, message: String)
        /// No clear answer (a timeout, a server error): it may have taken
        /// effect.
        case uncertain(String)
        case rateLimited(String)
        /// The dry-run client didn't send it: the command it would run, and
        /// why this build is a dry run.
        case dryRun(command: String, reason: String)
        /// Nirux's gate kept the merge back: it wasn't sent.
        case withheld(Withheld)

        var isUncertain: Bool {
            if case .uncertain = self { return true }
            return false
        }

        var isDryRun: Bool {
            if case .dryRun = self { return true }
            return false
        }
    }

    struct Request: Equatable, Sendable {
        enum Action: Equatable, Sendable {
            /// Read these, after waiting `after` seconds.
            case read([Read], after: TimeInterval)
            /// Never sent twice: after a failure the engine reads again.
            case mutate(Mutation)
        }

        let id: Int
        let action: Action

        var isMutation: Bool {
            if case .mutate = action { return true }
            return false
        }
    }

    enum Event: Equatable, Sendable {
        case start
        case stop
        case stopByLead
        /// Nirux quits: as `stop`, but a train that only waits for its checks is left to resume.
        case quit
        /// A train that a stop left waiting for its checks goes on.
        case resume
        /// Pull requests confirmed while a train runs.
        case add([ConfirmedEntry], by: NextList.Author = .user)
        /// The user took back their yes to these: they leave, the others go on.
        case takeBack(Set<Int>)
        case read(requestID: Int, Result<[Read: ReadResult], ReadFailure>)
        case mutated(requestID: Int, MutationResult)
    }

    /// A line for the journal: what the engine decided, and on which pull
    /// request.
    struct Note: Equatable, Sendable {
        let number: Int?
        let step: String
        let message: String
    }
}

// MARK: - What GitHub says

extension MergeQueue {
    struct PullRequestSnapshot: Equatable, Sendable {
        let number: Int
        let state: GitHub.PullRequestState
        let isDraft: Bool
        let headRefName: String
        let headOid: String
        let baseRefName: String
        /// GitHub's PR diff can still refer to an older commit of the target branch.
        var diffBase: String?
        var baseTip: String?
        /// Nil when GitHub no longer knows it (a deleted fork).
        let headRepository: GitHubRepository?
        /// MERGEABLE, CONFLICTING or UNKNOWN (GitHub is computing it).
        let mergeable: String
        let hasAutoMerge: Bool
        let isInMergeQueue: Bool
        let mergeCommit: String?
        let mergeCommitParents: [String]
        let url: String

        var isOpen: Bool { state == .open }
    }

    /// What the confirmation sheet shows of a pull request beyond its
    /// snapshot (section 4).
    struct PullRequestDetails: Equatable, Sendable {
        let title: String
        /// Destinations, one per changed file.
        let files: [String]
        /// It changes more files than `files` holds.
        let hasMoreFiles: Bool
        var head: String?
        var baseBranch: String?
        var allPathsKnown = false
        /// How many files GitHub counts as changed.
        var changedFiles: Int?
        var number: Int?
        var diffBase: String?
        var baseTip: String?
        /// The paths its renames took files from: changed as much as `files`.
        var movedFrom: [String] = []

        static let maxFiles = 100
        static let trainLimit = 3_000

        /// Every path it changes, a renamed file's old one included.
        var paths: [String] { files + movedFrom }

        /// Its checks ran its own version of the workflows.
        var changesWorkflows: Bool { paths.contains(where: MergeQueue.isWorkflow) }
    }

    static func isWorkflow(_ path: String) -> Bool { path.hasPrefix(".github/workflows/") }

    struct CommitChecks: Equatable, Sendable {
        struct CheckRun: Equatable, Sendable {
            let id: Int
            let name: String
            /// The GitHub Actions workflow that made it; nil for another app.
            let workflow: String?
            /// That workflow's id: two workflow files may share a name.
            let workflowID: Int?
            /// The app that made it (`github-actions`, `vercel`).
            let app: String?
            /// The workflow run to rerun; nil for another app's check.
            let workflowRunID: Int?
            /// QUEUED, IN_PROGRESS, COMPLETED…
            let status: String
            /// SUCCESS, FAILURE… once completed.
            let conclusion: String?
        }

        struct Status: Equatable, Sendable {
            let context: String
            /// SUCCESS, PENDING, FAILURE, ERROR, EXPECTED.
            let state: String
        }

        var runs: [CheckRun] = []
        var statuses: [Status] = []
    }

    /// An Actions job as GitHub ran it, or didn't.
    struct Job: Equatable, Sendable {
        let conclusion: String?
        let steps: Int
        let hasRunner: Bool
        /// The messages of its failure annotations.
        let failures: [String]

        /// GitHub's words on a job it cancelled for want of a runner.
        static let noRunnerNotice = "was not acquired by Runner"

        /// Cancelled before any step, on no runner, and GitHub says it found none. A cancellation alone doesn't say so,
        /// nor does its notice of short capacity, which a job that ran carries too.
        var gotNoRunner: Bool {
            conclusion?.lowercased() == "cancelled" && steps == 0 && !hasRunner && failures.contains { $0.contains(Self.noRunnerNotice) }
        }
    }

    struct Comparison: Equatable, Sendable {
        /// `ahead`, `behind`, `diverged` or `identical`.
        let status: String
        /// Commits of the head that the base doesn't have.
        let aheadBy: Int
        /// Commits of the base that the head doesn't have.
        let behindBy: Int
        /// The base's commit: the base branch's tip, when it names a branch.
        let baseCommit: String

        struct Diff: Equatable, Sendable {
            let head: String
            let paths: [String]
        }
        var diff: Diff?
    }

    struct CommitInfo: Equatable, Sendable {
        let sha: String
        /// `web-flow` for a commit GitHub made; nil for an email that isn't
        /// a GitHub account's.
        let committerLogin: String?
        let parents: [String]
        /// Two commits with the same tree hold the same files.
        var tree: String?
    }

    struct RateLimit: Equatable, Sendable {
        let coreRemaining: Int
        let coreReset: Date
        let graphQLRemaining: Int
        let graphQLReset: Date
    }

    /// The pull request's branch on this Mac.
    struct LocalState: Equatable, Sendable {
        /// The agents working or waiting on a dialog in its worktrees, or in
        /// another workspace's shell inside one: "claude working in “api”".
        var busyAgents: [String] = []
        var worktrees: [LocalWorktree] = []
    }

    /// A task open on this Mac, for the review passes it ran: the branch
    /// it is on now, and each pass's last run, with the branch it was
    /// recorded on.
    struct ReviewTask: Equatable, Sendable {
        /// Nil on a detached HEAD, or before git was read.
        let branch: String?
        let runs: [ReviewPass: ReviewRun]
    }

    struct LocalWorktree: Equatable, Sendable {
        enum Problem: Equatable, Sendable {
            case trackedChanges
            case unpushed
            case unreadable(String)
        }

        let path: String
        /// Nil: its tracked files are committed and its commits pushed.
        let problem: Problem?
    }
}

extension MergeQueue {
    /// What a dry run is, for the DRY RUN badge and the status bar.
    static let dryRunTooltip = "This build can’t change GitHub: its queue reads GitHub, then stops before its first "
        + "branch update, rerun or merge. Only the notarized release, on the real state, runs a real queue."

    /// The tooltip, with why this build is a dry run when it is known.
    static func dryRunTooltip(reason: String?) -> String {
        dryRunTooltip + (reason.map { "\nThis build: \($0)." } ?? "")
    }
}
