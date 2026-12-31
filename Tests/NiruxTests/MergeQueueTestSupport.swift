import Foundation
import XCTest
@testable import Nirux

/// Shared by the merge queue's tests: settings, commits, pull requests and
/// a scripted GitHub ("world") that answers the engine's reads.
enum MQ {
    static let widgets = GitHubRepository(owner: "acme", name: "widgets")

    /// git for a client's train where every rider merges: nothing runs.
    static let git = GitHubCLIQueueClient.Git(
        compose: { request, _, _ in
            let parts = request.riders.enumerated().map { MergeQueue.Train.Part(number: $1.number, commit: String(format: "%040x", $0 + 1)) }
            return .composed(MergeQueue.Composition(base: request.base, head: parts.last?.commit ?? request.base, tree: sha("7"),
                                                    parts: parts, leftOut: [], commits: Set(request.riders.map(\.head) + parts.map(\.commit))))
        },
        publish: { _, _, _ in .uncertain("a test pushes nothing") }
    )

    static func settings(
        requiredChecks: [String] = ["test"],
        postMergeWorkflow: String? = "nightly.yml",
        mergeMethod: BoardConfig.MergeMethod = .merge,
        repository: String = "acme/widgets"
    ) -> BoardConfig.QueueSettings {
        BoardConfig.QueueSettings(
            repository: repository,
            gitHubRepository: GitHubRepository(ownerAndName: repository) ?? widgets,
            baseBranch: "main",
            requiredChecks: requiredChecks,
            postMergeWorkflow: postMergeWorkflow,
            mergeMethod: mergeMethod,
            checksTimeoutMinutes: 30,
            postMergeTimeoutMinutes: 30
        )
    }

    /// A full SHA of one repeated hex digit: `sha("a")` is 40 a's.
    static func sha(_ digit: Character) -> String { String(repeating: digit, count: 40) }

    static func entry(_ number: Int, head: String, branch: String? = nil) -> MergeQueue.ConfirmedEntry {
        MergeQueue.ConfirmedEntry(number: number, head: head, branch: branch ?? "feat/\(number)")
    }

    static func stoppedConflict(number: Int = 12, branch: String = "feat/login") -> MergeQueue.SavedQueue {
        let engine = MergeQueue.Engine(settings: MQ.settings(), entries: [MQ.entry(number, head: MQ.sha("a"), branch: branch)])
        var saved = MergeQueue.SavedQueue(engine: engine, dryRun: false, savedAt: Date())
        let reason = MergeQueue.StopReason(kind: .conflict, message: "#\(number) conflicts with the base.")
        saved.status = .stopped
        saved.stopReason = reason
        saved.current = 0
        saved.entries[0].step = .stopped(reason)
        return saved
    }

    static func pullRequest(
        _ number: Int,
        head: String,
        branch: String? = nil,
        state: GitHub.PullRequestState = .open,
        isDraft: Bool = false,
        base: String = "main",
        diffBase: String? = nil, baseTip: String? = nil,
        repository: GitHubRepository? = widgets,
        mergeable: String = "MERGEABLE",
        autoMerge: Bool = false,
        inMergeQueue: Bool = false,
        mergeCommit: String? = nil,
        parents: [String] = []
    ) -> MergeQueue.PullRequestSnapshot {
        MergeQueue.PullRequestSnapshot(
            number: number, state: state, isDraft: isDraft, headRefName: branch ?? "feat/\(number)", headOid: head,
            baseRefName: base, diffBase: diffBase, baseTip: baseTip, headRepository: repository, mergeable: mergeable, hasAutoMerge: autoMerge,
            isInMergeQueue: inMergeQueue, mergeCommit: mergeCommit, mergeCommitParents: parents,
            url: "https://github.com/acme/widgets/pull/\(number)"
        )
    }

    static func checkRun(
        id: Int, name: String = "test", workflow: String? = "Tests", workflowID: Int? = nil, runID: Int? = 900,
        status: String = "COMPLETED", conclusion: String? = "SUCCESS"
    ) -> MergeQueue.CommitChecks.CheckRun {
        MergeQueue.CommitChecks.CheckRun(
            id: id, name: name, workflow: workflow, workflowID: workflowID,
            app: workflow == nil ? "some-app" : "github-actions",
            workflowRunID: runID, status: status, conclusion: conclusion
        )
    }

    static func checks(_ runs: MergeQueue.CommitChecks.CheckRun...) -> MergeQueue.CommitChecks {
        MergeQueue.CommitChecks(runs: runs, statuses: [])
    }

    static func run(
        _ id: Int, head: String, status: String = "completed", conclusion: String? = "success", event: String = "push",
        title: String? = nil
    ) -> GitHub.WorkflowRun {
        GitHub.WorkflowRun(id: id, status: status, conclusion: conclusion, headSha: head, event: event, title: title,
                       url: "https://github.com/acme/widgets/actions/runs/\(id)")
    }

    /// GitHub as the tests script it. Unscripted reads answer as a quiet
    /// repository would: no checks, nothing behind, no runs.
    struct World {
        var pullRequests: [Int: MergeQueue.PullRequestSnapshot] = [:]
        var details: [Int: MergeQueue.PullRequestDetails] = [:]
        var checks: [String: MergeQueue.CommitChecks] = [:]
        /// The checks of any commit `checks` doesn't name.
        var defaultChecks = MergeQueue.CommitChecks()
        var mainTip = MQ.sha("0")
        /// Branches other than main, at their tips.
        var branches: [String: String] = [:]
        /// Commits of `main` each head lacks.
        var behind: [String: Int] = [:]
        /// Answers for other compares, by read.
        var compares: [MergeQueue.Read: MergeQueue.Comparison?] = [:]
        var commits: [String: MergeQueue.CommitInfo] = [:]
        var baseRuns: [GitHub.WorkflowRun] = []
        var pushRuns: [String: [GitHub.WorkflowRun]] = [:]
        var local = MergeQueue.LocalState()
        /// Each branch's own, where it differs from `local`.
        var locals: [String: MergeQueue.LocalState] = [:]
        var isSignedIn = true
        var rateLimit = MergeQueue.RateLimit(
            coreRemaining: 5000, coreReset: Date(timeIntervalSince1970: 0),
            graphQLRemaining: 5000, graphQLReset: Date(timeIntervalSince1970: 0)
        )
        var baseMergeQueue = false
        /// The CI triage's answer on any failed run.
        var triage = MergeQueue.TriageAnswer.off
        /// Every open pull request's head; nil: those of `pullRequests`.
        var openHeads: [Int: String]?
        var viewer = MergeQueue.Identity(name: "Queue Tester", email: "7+tester@users.noreply.github.com")
        /// git's trains, by what they were composed from.
        var compositions: [MergeQueue.CompositionRequest: MergeQueue.CompositionAnswer] = [:]
        /// git's answer to any other request.
        var unscriptedComposition = MergeQueue.CompositionAnswer.failed("unscripted composition")
        /// The Actions jobs GitHub knows, by check run.
        var jobs: [Int: MergeQueue.Job] = [:]
        /// Why no failed job of a workflow run's attempt ran a step, by `attemptKey`.
        var neverRan: [String: String] = [:]

        func answer(_ read: MergeQueue.Read) -> MergeQueue.ReadResult? {
            switch read {
            case .auth: return isSignedIn ? .signedIn : nil
            case .rateLimit: return .rateLimit(rateLimit)
            case .baseMergeQueue: return .baseMergeQueue(baseMergeQueue)
            case .pullRequest(let number): return pullRequests[number].map { .pullRequest($0) }
            case .pullRequestDetails(let number, _):
                return .pullRequestDetails(details[number] ?? MergeQueue.PullRequestDetails(
                    title: "Change \(number)", files: ["Sources/\(number).swift"], hasMoreFiles: false
                ))
            case .checks(let sha): return .checks(checks[sha] ?? defaultChecks)
            case .compare(let base, let head, _):
                if let answer = compares[read] { return .comparison(answer) }
                if base == "main" {
                    let count = behind[head, default: 0]
                    return .comparison(MergeQueue.Comparison(
                        status: count > 0 ? "diverged" : "ahead", aheadBy: 1, behindBy: count, baseCommit: mainTip
                    ))
                }
                // A commit compared with main: already in it, main not past it.
                return .comparison(MergeQueue.Comparison(status: "identical", aheadBy: 0, behindBy: 0, baseCommit: base))
            case .commit(let sha): return commits[sha].map { .commit($0) }
            case .baseRuns: return .runs(baseRuns)
            case .pushRuns(let commit): return .runs(pushRuns[commit] ?? [])
            case .local(let branch, _): return .local(locals[branch] ?? local)
            case .branch(let name): return .branch(name == "main" ? mainTip : branches[name])
            case .triage: return .triage(triage)
            case .openHeads: return .openHeads(openHeads ?? pullRequests.filter(\.value.isOpen).mapValues(\.headOid))
            case .viewer: return .viewer(viewer)
            case .jobs(let ids): return .jobs(jobs.filter { ids.contains($0.key) })
            case .neverRan(let run, let attempt):
                let latest = pushRuns.values.joined().filter { $0.id == run }.map(\.attempt).max() ?? attempt
                return .neverRan(latest: latest, reason: latest == attempt ? neverRan["\(run)#\(attempt)"] : nil)
            case .composition(let request): return compositions[request].map { .composition($0) }
            case .pullRequests(let head):
                return .pullRequests(pullRequests.values.filter { $0.headRefName == head }.sorted { $0.number > $1.number })
            }
        }

        /// A pull request `number` at `head`, merged as `commit` on `mainTip`.
        mutating func merge(_ number: Int, as commit: String) {
            guard let open = pullRequests[number] else { return }
            pullRequests[number] = MQ.pullRequest(number, head: open.headOid, state: .merged, mergeCommit: commit,
                                                  parents: [mainTip, open.headOid])
            mainTip = commit
        }

        /// A push by someone with write access: GitHub keeps an armed
        /// auto-merge on the new head (probe #978).
        mutating func push(_ number: Int, head: String) {
            guard let open = pullRequests[number] else { return }
            pullRequests[number] = MQ.pullRequest(number, head: head, branch: open.headRefName, autoMerge: open.hasAutoMerge)
        }

        /// What GitHub does once the required checks pass on a pull request
        /// set to auto-merge: it merges the head it has now.
        mutating func runAutoMerge(_ number: Int, as commit: String) {
            guard let open = pullRequests[number], open.isOpen, open.hasAutoMerge,
                  checks[open.headOid].map({ MergeQueue.judge($0, required: ["test"]).allRequiredGreen }) == true
            else { return }
            merge(number, as: commit)
        }
    }

    /// The engine, a clock, and helpers to answer its requests.
    struct Harness {
        var engine: MergeQueue.Engine
        var now: TimeInterval = 1_000
        var notes: [MergeQueue.Note] = []
        /// Every mutation the engine asked for, in order.
        var mutations: [MergeQueue.Mutation] = []

        init(
            settings: BoardConfig.QueueSettings = MQ.settings(), entries: [MergeQueue.ConfirmedEntry], cadence: MergeQueue.Cadence = .standard
        ) {
            engine = MergeQueue.Engine(settings: settings, entries: entries, cadence: cadence)
        }

        var phase: MergeQueue.Phase { engine.phase }

        var stopReason: MergeQueue.StopReason? {
            if case .stopped(let reason) = engine.phase { return reason }
            return nil
        }

        var pendingReads: [MergeQueue.Read]? {
            if case .read(let reads, _)? = engine.request?.action { return reads }
            return nil
        }

        var pendingDelay: TimeInterval? {
            if case .read(_, let delay)? = engine.request?.action { return delay }
            return nil
        }

        var pendingMutation: MergeQueue.Mutation? {
            if case .mutate(let mutation)? = engine.request?.action { return mutation }
            return nil
        }

        mutating func send(_ event: MergeQueue.Event) {
            let output = engine.handle(event, now: now)
            notes += output.notes
            if case .mutate(let mutation)? = output.request?.action { mutations.append(mutation) }
        }

        mutating func start() { send(.start) }

        /// Answers the pending batch of reads from `world`, after its delay.
        mutating func answer(_ world: World) {
            guard let request = engine.request, case .read(let reads, let delay) = request.action else {
                return XCTFail("no read pending")
            }
            now += delay
            var answers: [MergeQueue.Read: MergeQueue.ReadResult] = [:]
            for read in reads { answers[read] = world.answer(read) }
            send(.read(requestID: request.id, .success(answers)))
        }

        mutating func fail(_ failure: MergeQueue.ReadFailure) {
            guard let request = engine.request, case .read(_, let delay) = request.action else {
                return XCTFail("no read pending")
            }
            now += delay
            send(.read(requestID: request.id, .failure(failure)))
        }

        mutating func mutated(_ result: MutationResult) {
            guard let request = engine.request, request.isMutation else { return XCTFail("no mutation pending") }
            send(.mutated(requestID: request.id, result))
        }

        typealias MutationResult = MergeQueue.MutationResult

        /// Answers reads from `world` until `isDone`, or fails.
        mutating func answer(_ world: World, until isDone: (Harness) -> Bool, limit: Int = 500) {
            for _ in 0..<limit {
                if isDone(self) { return }
                guard pendingReads != nil else { return XCTFail("no read pending: \(phase)") }
                answer(world)
            }
            XCTFail("never got there")
        }

        /// Answers reads from `world` until the engine asks for a mutation
        /// (returned), stops or finishes.
        @discardableResult
        mutating func run(_ world: World, limit: Int = 1_000) -> MergeQueue.Mutation? {
            for _ in 0..<limit {
                guard let request = engine.request else { return nil }
                if case .mutate(let mutation) = request.action { return mutation }
                answer(world)
            }
            XCTFail("the engine kept reading")
            return nil
        }

        func noted(_ text: String) -> Bool {
            notes.contains { $0.message.contains(text) }
        }
    }
}

/// A typed fake GitHub for the merge queue: answers reads from a world,
/// records every call, never runs gh.
final class FakeQueueClient: MergeQueueGitHub, @unchecked Sendable {
    let isDryRun: Bool
    var allowsLeadStart: Bool { !isDryRun }
    private let lock = NSLock()
    private var world: MQ.World
    private var recordedReads: [MergeQueue.Read] = []
    private var recordedMutations: [MergeQueue.Mutation] = []

    init(world: MQ.World = MQ.World(), isDryRun: Bool = false) {
        self.world = world
        self.isDryRun = isDryRun
    }

    var reads: [MergeQueue.Read] { lock.withLock { recordedReads } }
    var mutations: [MergeQueue.Mutation] { lock.withLock { recordedMutations } }

    func update(_ change: (inout MQ.World) -> Void) {
        lock.withLock { change(&world) }
    }

    func pullRequestHead(_ number: Int) -> String? { lock.withLock { world.pullRequests[number]?.headOid } }

    func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
        lock.withLock {
            recordedReads.append(read)
            return world.answer(read).map { .success($0) } ?? .failure(.noAnswer("unscripted \(read)"))
        }
    }

    func compose(
        _ request: MergeQueue.CompositionRequest, folders: [String], settings: BoardConfig.QueueSettings
    ) -> MergeQueue.CompositionAnswer {
        lock.withLock { world.compositions[request] ?? world.unscriptedComposition }
    }

    func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
        lock.withLock {
            recordedMutations.append(mutation)
            if isDryRun { return .dryRun(command: commandLine(mutation, settings: settings), reason: "a test") }
            switch mutation {
            case .disarmAutoMerge(let number):
                guard let open = world.pullRequests[number], open.isOpen else { break }
                world.pullRequests[number] = MQ.pullRequest(number, head: open.headOid, branch: open.headRefName)
            default:
                break
            }
            return .sent
        }
    }

    func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String {
        "gh \(mutation)"
    }
}

extension MergeQueueController {
    /// Waiting for the checks between two looks, no call out: a Stop then
    /// ends the queue at once.
    var waitsBetweenLooks: Bool {
        guard case .waitingForChecks? = engine?.currentEntry?.step,
              case .read(_, let after)? = engine?.request?.action else { return false }
        return after > 0
    }
}

extension MergeQueueLock {
    /// Whether a queue holds the repository's lock, once the controllers'
    /// pending writes (after which they let go) are done.
    static func isHeld(repository: GitHubRepository, folder: URL) -> Bool {
        MergeQueueController.waitForFiles()
        guard let lock = acquire(repository: repository, folder: folder) else { return true }
        lock.release()
        return false
    }
}
