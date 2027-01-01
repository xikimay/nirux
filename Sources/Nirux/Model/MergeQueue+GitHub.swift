import Foundation
import Security

// MARK: - Client

/// The merge queue's `gh` calls (docs/design/project-board.md, section 3): reads
/// by commit, and the three mutations. Separate from the board's client,
/// which only reads. Each call runs `gh` and blocks: never on the main
/// thread. The shell holds the client, so tests inject a fake: GitHub's
/// runners have `gh`, and a test must never reach the network.
protocol MergeQueueGitHub: Sendable {
    /// Mutations go to the journal only (a dev build).
    var isDryRun: Bool { get }
    var allowsLeadStart: Bool { get }
    /// One GitHub read. `.local` isn't one: the driver reads it.
    func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure>
    /// git's train for `request` (section 3.9), borrowing the objects of
    /// the clones in `folders`.
    func compose(
        _ request: MergeQueue.CompositionRequest, folders: [String], settings: BoardConfig.QueueSettings
    ) -> MergeQueue.CompositionAnswer
    /// Sent once: the engine never sends a mutation again.
    func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult
    /// What a mutation runs, for the journal.
    func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String
}

extension MergeQueueGitHub {
    var allowsLeadStart: Bool { false }

    func compose(
        _ request: MergeQueue.CompositionRequest, folders: [String], settings: BoardConfig.QueueSettings
    ) -> MergeQueue.CompositionAnswer {
        .failed(GitHubCLIQueueClient.noGit)
    }
}

extension MergeQueue {
    /// What a signature check found (see `releaseRequirement`).
    enum ReleaseSignature: Equatable, Sendable {
        case release
        /// The Security framework's status for the step that failed.
        case notRelease(OSStatus)

        /// Statuses that mean the check itself was misused (flags, a bad
        /// requirement, a bad argument), not that the code isn't the release:
        /// such an error once kept the nightly from shipping.
        static let misuse: Set<OSStatus> = [
            errSecCSInvalidFlags, errSecCSReqInvalid, errSecCSReqUnsupported, errSecCSInvalidObjectRef, errSecParam
        ]

        var isMisuse: Bool {
            if case .notRelease(let status) = self { return Self.misuse.contains(status) }
            return false
        }

        /// "OSStatus -67050: code failed to satisfy specified code requirement(s)".
        var detail: String {
            guard case .notRelease(let status) = self else { return "the notarized release" }
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown error"
            return "OSStatus \(status): \(message)" + (isMisuse ? " (the check was misused)" : "")
        }
    }

    enum LiveDecision: Equatable {
        case release, manualOverride, dryRun(String)

        var isLive: Bool {
            if case .dryRun = self { return false }
            return true
        }

        var reason: String {
            switch self {
            case .release: "the notarized release on the real state"
            case .manualOverride: "NIRUX_MERGE_QUEUE_LIVE=1"
            case .dryRun(let reason): reason
            }
        }
    }

    /// Whether this build may change GitHub, and why, for the log and a dry
    /// run's stop: the notarized release run on the real state, or any
    /// build with `NIRUX_MERGE_QUEUE_LIVE=1`. Agents build and click through
    /// Nirux inside Nirux on a state of their own (`NIRUX_STATE_DIR`, which
    /// the installed app never sets), and LaunchServices opens a bundle with
    /// no variable at all: their builds aren't notarized, and a bundle next
    /// to a `Package.swift` (`scripts/bundle.sh`'s, in a checkout) is
    /// refused even if someone notarized it by hand. The signature is only
    /// asked for when the rest doesn't decide.
    static func liveDecision(
        environment: [String: String], bundleURL: URL, signature: () -> ReleaseSignature
    ) -> LiveDecision {
        if let decided = decisionWithoutSignature(environment: environment, bundleURL: bundleURL) { return decided }
        let result = signature()
        return result == .release
            ? .release
            : .dryRun("not the notarized release (\(result.detail))")
    }

    /// The decision when it doesn't need the signature; nil when it does.
    static func decisionWithoutSignature(environment: [String: String], bundleURL: URL) -> LiveDecision? {
        if environment["NIRUX_MERGE_QUEUE_LIVE"] == "1" { return .manualOverride }
        guard (environment["NIRUX_STATE_DIR"] ?? "").isEmpty else { return .dryRun("NIRUX_STATE_DIR is set") }
        guard bundleURL.pathExtension == "app" else { return .dryRun("not an app bundle") }
        let checkoutManifest = bundleURL.deletingLastPathComponent().appendingPathComponent("Package.swift").path
        guard !FileManager.default.fileExists(atPath: checkoutManifest) else { return .dryRun("a build inside a checkout") }
        return nil
    }

    /// The nightly's signature: a Developer ID Application certificate, and
    /// Apple's notarization, stapled to the app so it is checked offline.
    /// The nightly runs `Nirux --check-release-signature` on the app it
    /// publishes, so a release whose queue would stay a dry run fails there.
    static let releaseRequirement = "anchor apple generic"
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and notarized"

    /// `releaseRequirement` compiled, or the status that refused it.
    private static func requirement() -> (requirement: SecRequirement?, status: OSStatus) {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(releaseRequirement as CFString, [], &requirement)
        return (status == errSecSuccess ? requirement : nil, status)
    }

    /// This running process against `releaseRequirement`, with its path.
    /// Default flags check what establishes its identity against the code
    /// the kernel runs. (A static check's flags, such as
    /// kSecCSDoNotValidateResources, are refused here: errSecCSInvalidFlags.)
    static func ownReleaseSignature() -> (signature: ReleaseSignature, path: String?) {
        var code: SecCode?
        var status = SecCodeCopySelf([], &code)
        guard status == errSecSuccess, let code else { return (.notRelease(status), nil) }
        // Where it runs from, for the nightly's log only.
        var staticCode: SecStaticCode?
        var url: CFURL?
        let path = SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess
            && staticCode.map { SecCodeCopyPath($0, [], &url) == errSecSuccess } == true ? (url as URL?)?.path : nil
        let (requirement, requirementStatus) = requirement()
        guard let requirement else { return (.notRelease(requirementStatus), path) }
        status = SecCodeCheckValidity(code, [], requirement)
        return (status == errSecSuccess ? .release : .notRelease(status), path)
    }

    /// The app (or binary) at `path` against `releaseRequirement`: its
    /// signature, sealed resources and requirement, as on disk. For a
    /// downloaded nightly, say.
    static func releaseSignature(atPath path: String) -> ReleaseSignature {
        var staticCode: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path).standardizedFileURL as CFURL, [], &staticCode)
        guard status == errSecSuccess, let staticCode else { return .notRelease(status) }
        let (requirement, requirementStatus) = requirement()
        guard let requirement else { return .notRelease(requirementStatus) }
        status = SecStaticCodeCheckValidity(staticCode, [], requirement)
        return status == errSecSuccess ? .release : .notRelease(status)
    }

    /// This process's signature, kept once it is definitive: the release,
    /// or code that fails the requirement or isn't signed. Anything else (a
    /// busy system service, a bundle replaced mid-check) is checked again
    /// the next time a queue asks.
    static func currentSignature() -> ReleaseSignature {
        if let known = knownSignature.value { return known }
        let signature = ownReleaseSignature().signature
        if [.release, .notRelease(errSecCSReqFailed), .notRelease(errSecCSUnsigned)].contains(signature) {
            knownSignature.value = signature
        }
        return signature
    }

    private static let knownSignature = LockedSignature()

    private final class LockedSignature: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ReleaseSignature?
        var value: ReleaseSignature? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// Checks the signature off the main thread as Nirux launches, when the
    /// decision needs it: an install may replace the bundle later. A queue
    /// opened before it ends checks it itself, on the thread that asks (the
    /// main thread, from the board), in about a tenth of a second.
    static func checkSignatureAtLaunch(
        environment: [String: String] = ProcessInfo.processInfo.environment, bundleURL: URL = Bundle.main.bundleURL
    ) {
        guard decisionWithoutSignature(environment: environment, bundleURL: bundleURL) == nil else { return }
        DispatchQueue.global(qos: .utility).async { _ = currentSignature() }
    }

    /// `Nirux --check-release-signature [path]`. Without a path: this app,
    /// with the requirement, the Security status and the queue's decision
    /// in this process's environment; exits 0 only when its queue would be
    /// live. With a path: that app's files; exits 0 for the release. Either
    /// way 1 for anything else, and 2 for a misused check or wrong
    /// arguments.
    static func checkReleaseSignatureCommand(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL
    ) -> Int32 {
        let usage = "usage: Nirux --check-release-signature [path-to-app]"
        guard arguments.count <= 1 else {
            print(usage)
            return 2
        }
        if let path = arguments.first {
            guard FileManager.default.fileExists(atPath: path) else {
                print("no app at \(path)\n\(usage)")
                return 2
            }
            let signature = releaseSignature(atPath: path)
            print("app: \(path)\nrequirement: \(releaseRequirement)\nresult: \(signature.detail)")
            return signature == .release ? 0 : signature.isMisuse ? 2 : 1
        }
        let (signature, path) = ownReleaseSignature()
        let decision = liveDecision(environment: environment, bundleURL: bundleURL) { signature }
        print("app: \(path ?? "(this process)")\nrequirement: \(releaseRequirement)\nresult: \(signature.detail)\n"
            + "merge queue: \(decision.isLive ? "live" : "dry run"): \(decision.reason)")
        return signature.isMisuse ? 2 : decision.isLive ? 0 : 1
    }

    /// The client this build runs its queues with: `live`, or a dry run of
    /// it that reads GitHub and journals the mutations it would make, and
    /// says why.
    static func client(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        signature: @autoclosure () -> ReleaseSignature = currentSignature(),
        live: (_ dryRun: Bool) -> GitHubCLIQueueClient = GitHubCLIQueueClient.installed(dryRun:)
    ) -> any MergeQueueGitHub {
        let decision = liveDecision(environment: environment, bundleURL: bundleURL, signature: signature)
        NSLog("[MergeQueue] %@: %@", decision.isLive ? "live" : "dry run", decision.reason)
        if case .dryRun(let reason) = decision { return DryRunQueueClient(wrapped: live(true), reason: reason) }
        var client = live(false)
        client.allowsLeadStart = decision == .release
        return client
    }
}

/// Reads through `wrapped`; mutations are never sent, only described.
struct DryRunQueueClient: MergeQueueGitHub {
    let wrapped: any MergeQueueGitHub
    /// Why this build is a dry run, for the queue's stop.
    var reason = "a dry run"

    var isDryRun: Bool { true }

    func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
        wrapped.read(read, settings: settings)
    }

    /// Composed for real: only the push isn't sent.
    func compose(
        _ request: MergeQueue.CompositionRequest, folders: [String], settings: BoardConfig.QueueSettings
    ) -> MergeQueue.CompositionAnswer {
        wrapped.compose(request, folders: folders, settings: settings)
    }

    func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
        .dryRun(command: wrapped.commandLine(mutation, settings: settings), reason: reason)
    }

    func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String {
        wrapped.commandLine(mutation, settings: settings)
    }
}

/// The real client: `gh` run by `run`. Every call names github.com
/// (`--repo github.com/…`, `--hostname github.com`): a terminal's
/// `GH_HOST` would otherwise send it to another server.
struct GitHubCLIQueueClient: MergeQueueGitHub {
    /// git for a train (section 3.9): composed on this Mac, pushed signed
    /// in as gh is.
    struct Git: Sendable {
        var compose: @Sendable (
            _ request: MergeQueue.CompositionRequest, _ folders: [String], _ settings: BoardConfig.QueueSettings
        ) -> MergeQueue.CompositionAnswer
        var publish: @Sendable (_ branch: String, _ commit: String, _ settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult

        /// A dry run composes in a repository of its own: another Nirux's
        /// live queue may be between its composition and its push.
        static func installed(dryRun: Bool) -> Git {
            Git(
                compose: { request, folders, settings in
                    MergeQueue.Composer.installed(folders: folders, settings: settings, dryRun: dryRun, forecast: request.isForecast)
                        .compose(request)
                },
                publish: { branch, commit, settings in
                    MergeQueue.Composer.installed(folders: [], settings: settings, dryRun: dryRun).publish(branch: branch, commit: commit)
                }
            )
        }
    }

    let gh: GitHub.CLI.Runner
    /// None unless given: with a test's `gh` alone, no call reaches the network.
    var git: Git?
    fileprivate(set) var allowsLeadStart = false

    init(gh: @escaping GitHub.CLI.Runner, git: Git? = nil) {
        self.gh = gh
        self.git = git
    }

    var isDryRun: Bool { false }

    static let readTimeout: TimeInterval = 60
    static let mutationTimeout: TimeInterval = 120
    static let noGit = "this queue was given no git to compose a train with"

    static func installed(dryRun: Bool) -> GitHubCLIQueueClient {
        GitHubCLIQueueClient(gh: GitHub.CLI.installed, git: .installed(dryRun: dryRun))
    }

    func compose(
        _ request: MergeQueue.CompositionRequest, folders: [String], settings: BoardConfig.QueueSettings
    ) -> MergeQueue.CompositionAnswer {
        git?.compose(request, folders, settings) ?? .failed(Self.noGit)
    }

    // MARK: Reads

    func read(_ read: MergeQueue.Read, settings: BoardConfig.QueueSettings) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
        let repository = settings.repository
        switch read {
        case .auth:
            return call(Self.authArguments).map { _ -> MergeQueue.ReadResult in .signedIn }.flatMapError { error in
                switch error {
                // No answer or a rate limit: retried or paused like any read.
                case .ghMissing, .notSignedIn, .rateLimited, .secondaryRateLimit, .noAnswer:
                    return .failure(error)
                case .refused, .unreadable:
                    return .failure(.notSignedIn(error.message))
                }
            }
        case .rateLimit:
            return parse(call(Self.rateLimitArguments), MergeQueue.parseRateLimit).map { .rateLimit($0) }
        case .baseMergeQueue:
            // A `merge_queue` rule, or GraphQL's mergeQueue, which also
            // sees classic branch protection.
            let rules = call(Self.rulesArguments(repository: repository, branch: settings.baseBranch))
            return parse(rules, MergeQueue.parseRulesRequireMergeQueue).flatMapError { error in
                guard case .refused(403?, "Upgrade to GitHub Pro or make this repository public to enable this feature.") = error
                else { return .failure(error) }
                return .success(false)
            }.flatMap { hasRule in
                parse(call(Self.mergeQueueArguments(repository: repository, branch: settings.baseBranch)),
                      MergeQueue.parseMergeQueue).map { .baseMergeQueue(hasRule || $0) }
            }
        case .pullRequest(let number):
            return parse(call(Self.pullRequestArguments(repository: repository, number: number)),
                         MergeQueue.parsePullRequest).map { .pullRequest($0) }
        case .pullRequestDetails(let number, let cadence):
            return parse(call(Self.pullRequestDetailsArguments(repository: repository, number: number)),
                         MergeQueue.parsePullRequestDetails).map { first in
                .pullRequestDetails(fileDetails(first, number: number, settings: settings, cadence: cadence))
            }
        case .checks(let sha):
            return call(Self.checksArguments(repository: repository, sha: sha)).flatMap { output in
                MergeQueue.parseChecks(output, sha: sha).map { .checks($0) }
            }
        case .compare(let base, let head, let includeFiles):
            switch call(Self.compareArguments(repository: repository, base: base, head: head, includeFiles: includeFiles)) {
            case .success(let output):
                return MergeQueue.parseComparison(output, includeFiles: includeFiles).map { .success(.comparison($0)) }
                    ?? .failure(.unreadable("compare"))
            case .failure(.refused(404?, _)):
                return .success(.comparison(nil))
            case .failure(let error):
                return .failure(error)
            }
        case .commit(let sha):
            return parse(call(Self.commitArguments(repository: repository, sha: sha)), MergeQueue.parseCommit)
                .map { .commit($0) }
        case .baseRuns, .pushRuns:
            guard let workflow = settings.postMergeWorkflow else { return .success(.runs([])) }
            var commit: String?
            if case .pushRuns(let sha) = read { commit = sha }
            return parse(call(Self.runArguments(repository: repository, workflow: workflow, branch: settings.baseBranch,
                                                pushCommit: commit)),
                         GitHub.parseWorkflowRuns).map { .runs($0) }
        case .local:
            return .failure(.unreadable("the local worktrees aren’t a GitHub read"))
        case .triage:
            return .failure(.unreadable("the CI triage isn’t a GitHub read"))
        case .composition:
            return .failure(.unreadable("a train is composed on this Mac, not read from GitHub"))
        case .jobs(let checkRuns):
            var jobs: [Int: MergeQueue.Job] = [:]
            for id in checkRuns {
                let job = call(Self.jobArguments(repository: repository, job: id)).flatMap { job in
                    parse(call(Self.annotationsArguments(repository: repository, checkRun: id))) { MergeQueue.parseJob(job, failures: $0) }
                }
                switch job {
                case .success(let job): jobs[id] = job
                // Another app's check run, or a job GitHub no longer keeps: nothing known of it.
                case .failure(.refused(404?, _)): continue
                case .failure(let error): return .failure(error)
                }
            }
            return .success(.jobs(jobs))
        case .neverRan(let run, let attempt):
            return neverRan(CIFailure.Run(repository: "\(GitHub.host)/\(repository)", id: run), attempt: attempt)
        case .openHeads:
            return parse(call(Self.openHeadsArguments(repository: repository)), MergeQueue.parseOpenHeads).map { .openHeads($0) }
        case .viewer:
            return parse(call(Self.viewerArguments), MergeQueue.parseViewer).map { .viewer($0) }
        case .branch(let name):
            return parse(call(Self.branchArguments(repository: repository, branch: name)), MergeQueue.parseBranchTip)
                .map { .branch($0) }
        case .pullRequests(let head):
            return parse(call(Self.pullRequestsArguments(repository: repository, head: head)), MergeQueue.parsePullRequests)
                .map { .pullRequests($0) }
        }
    }

    /// Why no failed job of `run` ran a step (`CITriage.neverRanReason`): each needs a reason. GitHub refusing to say is
    /// none.
    private func neverRan(_ run: CIFailure.Run, attempt: Int) -> Result<MergeQueue.ReadResult, GitHub.CLI.Failure> {
        parse(call(CITriageInvestigation.runViewArguments(run)), CITriage.runFacts).flatMap { facts in
            guard facts.attempt >= attempt else { return .failure(.noAnswer("GitHub still shows attempt \(facts.attempt) of run \(run.id)")) }
            let unknown = MergeQueue.ReadResult.neverRan(latest: facts.attempt, reason: nil)
            guard facts.attempt == attempt else { return .success(unknown) }
            var reasons: [String] = []
            for job in facts.redJobs {
                guard job.stepCount == 0, let arguments = CITriageInvestigation.annotationsArguments(run, job: job) else { return .success(unknown) }
                switch call(arguments).map(CITriageInvestigation.annotations).map(CITriage.neverRanReason) {
                case .success(let reason?): reasons.append(reason)
                case .success(nil): return .success(unknown)
                case .failure(let error): return .failure(error)
                }
            }
            return .success(.neverRan(latest: attempt, reason: reasons.first))
        }.flatMapError { error in
            if case .refused = error { return .success(.neverRan(latest: attempt, reason: nil)) }
            return .failure(error)
        }
    }

    private func fileDetails(
        _ first: MergeQueue.FilePage, number: Int, settings: BoardConfig.QueueSettings, cadence: MergeQueue.Cadence
    ) -> MergeQueue.PullRequestDetails {
        let revision = first.revision
        let count = revision.changedFiles
        let size = MergeQueue.PullRequestDetails.maxFiles
        let limit = cadence == .train ? MergeQueue.PullRequestDetails.trainLimit : size
        let incomplete = first.details(nodes: first.files.nodes, allPathsKnown: false)
        guard revision.number == number, revision.baseRefName == settings.baseBranch,
              incomplete.head != nil, incomplete.diffBase != nil, (1...limit).contains(count),
              cadence != .train || first.baseTip != nil else { return incomplete }

        let repository = settings.repository
        var nodes: [MergeQueue.FilePage.Node] = []
        var paths = Set<String>()
        var cursors = Set<String>()
        var page = first
        for offset in stride(from: 0, to: count, by: size) {
            guard page.revision == revision, page.baseTip == first.baseTip,
                  page.files.nodes.count == min(size, count - offset) else { return incomplete }
            for node in page.files.nodes {
                guard node.restStatus != nil, MergeQueue.validFilePath(node.path), paths.insert(node.path).inserted else { return incomplete }
                nodes.append(node)
            }
            let info = page.files.pageInfo
            guard info.hasNextPage == (nodes.count < count) else { return incomplete }
            if count <= size { break }
            guard let cursor = info.endCursor, !cursor.isEmpty, cursors.insert(cursor).inserted else { return incomplete }
            if !info.hasNextPage { break }
            let arguments = Self.pullRequestDetailsArguments(repository: repository, number: number, after: cursor)
            guard let data = try? call(arguments).get(),
                  let next = MergeQueue.parsePullRequestDetails(data) else { return incomplete }
            page = next
        }

        let renamed = nodes.contains { $0.changeType == "RENAMED" }
        if !renamed && count <= size { return first.details(nodes: nodes, allPathsKnown: true) }
        let sources = renamed ? renameSources(nodes, repository: repository, number: number) : []
        guard let sources else { return incomplete }
        guard let after = try? call(Self.fileRevisionArguments(repository: repository, number: number)).get(),
              (try? JSONDecoder().decode(MergeQueue.FileRevision.self, from: after)) == revision else { return incomplete }
        return first.details(nodes: nodes, allPathsKnown: true, movedFrom: sources)
    }

    private func renameSources(_ nodes: [MergeQueue.FilePage.Node], repository: String, number: Int) -> [String]? {
        let size = MergeQueue.PullRequestDetails.maxFiles
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var files: [MergeQueue.RESTFile] = []
        for offset in stride(from: 0, to: nodes.count, by: size) {
            let arguments = Self.pullRequestFilesArguments(repository: repository, number: number, page: offset / size + 1)
            guard let data = try? call(arguments).get(),
                  let list = try? decoder.decode([MergeQueue.RESTFile].self, from: data),
                  list.count == min(size, nodes.count - offset) else { return nil }
            files += list
        }
        return MergeQueue.renameSources(files, matching: nodes)
    }

    // MARK: Mutations

    func mutate(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> MergeQueue.MutationResult {
        if case .publishTrain(let branch, let commit) = mutation {
            return git?.publish(branch, commit, settings) ?? .refused(status: nil, message: Self.noGit)
        }
        switch gh(.init(Self.mutationArguments(mutation, repository: settings.repository), timeout: Self.mutationTimeout))
            .flatMap(\.result) {
        case .success: return .sent
        case .failure(let error): return Self.mutationResult(error)
        }
    }

    func commandLine(_ mutation: MergeQueue.Mutation, settings: BoardConfig.QueueSettings) -> String {
        let program = if case .publishTrain = mutation { "git" } else { "gh" }
        return ([program] + Self.mutationArguments(mutation, repository: settings.repository)).map(Self.shellQuoted).joined(separator: " ")
    }

    static func mutationResult(_ error: GitHub.CLI.Failure) -> MergeQueue.MutationResult {
        switch error {
        case .ghMissing: return .refused(status: nil, message: GitHub.CLI.missing)
        case .notSignedIn: return .refused(status: 401, message: error.message)
        case .rateLimited: return .rateLimited("API rate limit exceeded")
        case .secondaryRateLimit(let message): return .rateLimited(message)
        case .refused(let status, let message): return .refused(status: status, message: message)
        case .noAnswer(let message): return .uncertain(message)
        case .unreadable: return .uncertain(error.message)
        }
    }

    // MARK: Running gh

    /// gh's standard output when it exited 0, else its error.
    private func call(_ arguments: [String]) -> Result<Data, GitHub.CLI.Failure> {
        Self.withReset(gh(.init(arguments, timeout: Self.readTimeout)).flatMap(\.result), gh: gh, timeout: Self.readTimeout)
    }

    /// `read`, a primary rate limit with when it resets: `rate_limit`
    /// (free) says.
    static func withReset(
        _ read: Result<Data, GitHub.CLI.Failure>, gh: GitHub.CLI.Runner, timeout: TimeInterval
    ) -> Result<Data, GitHub.CLI.Failure> {
        guard case .failure(.rateLimited) = read else { return read }
        let limit = try? gh(.init(rateLimitArguments, timeout: timeout)).flatMap(\.result).get()
        return .failure(.rateLimited(resetAt: limit.flatMap(MergeQueue.parseRateLimit).flatMap(resetOfExhaustedPool)))
    }

    private func parse<Value>(
        _ output: Result<Data, GitHub.CLI.Failure>, _ parser: (Data) -> Value?
    ) -> Result<Value, GitHub.CLI.Failure> {
        output.flatMap { output in parser(output).map { .success($0) } ?? .failure(.unreadable(output: output)) }
    }

    /// The later reset of the pools with nothing left.
    static func resetOfExhaustedPool(_ limit: MergeQueue.RateLimit) -> Date? {
        [(limit.coreRemaining, limit.coreReset), (limit.graphQLRemaining, limit.graphQLReset)]
            .filter { $0.0 == 0 }.map(\.1).max()
    }

    /// Plain words stay as they are, so the journal reads like the command
    /// typed by hand.
    static func shellQuoted(_ argument: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:@%+,")
        guard !argument.isEmpty, argument.unicodeScalars.allSatisfy(safe.contains) else {
            return argument.shellQuoted
        }
        return argument
    }

    // MARK: Arguments

    /// A branch or a commit in a REST path: everything but unreserved
    /// characters percent-encoded, `/`, `#` and `%` included.
    static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
        )) ?? value
    }

    /// The active account only: another account's stale token doesn't
    /// make the one gh uses signed out.
    static let authArguments = ["auth", "status", "--hostname", GitHub.host, "--active"]
    static let rateLimitArguments = ["api", "--hostname", GitHub.host, "rate_limit"]

    static func rulesArguments(repository: String, branch: String) -> [String] {
        ["api", "--hostname", GitHub.host, "repos/\(repository)/rules/branches/\(pathComponent(branch))?per_page=100"]
    }

    static func mergeQueueArguments(repository: String, branch: String) -> [String] {
        GitHub.CLI.graphQL(mergeQueueQuery, strings: GitHub.CLI.repositoryVariables(repository) + [("branch", branch)])
    }

    static func pullRequestArguments(repository: String, number: Int) -> [String] {
        GitHub.CLI.graphQL(pullRequestQuery, strings: GitHub.CLI.repositoryVariables(repository), integers: [("number", number)])
    }

    static func pullRequestDetailsArguments(repository: String, number: Int, after: String? = nil) -> [String] {
        var strings = GitHub.CLI.repositoryVariables(repository)
        if let after { strings.append(("after", after)) }
        return GitHub.CLI.graphQL(pullRequestDetailsQuery, strings: strings, integers: [("number", number)])
    }

    /// REST's list of its files, a page: it holds a renamed file's old path, which GraphQL doesn't.
    static func pullRequestFilesArguments(repository: String, number: Int, page: Int) -> [String] {
        let query = "per_page=\(MergeQueue.PullRequestDetails.maxFiles)&page=\(page)"
        return ["api", "--hostname", GitHub.host, "repos/\(repository)/pulls/\(number)/files?\(query)",
         "--jq", "[.[] | {filename, previous_filename, status}]"]
    }

    static func fileRevisionArguments(repository: String, number: Int) -> [String] {
        ["api", "--hostname", GitHub.host, "repos/\(repository)/pulls/\(number)", "--jq",
         "{number, headRefOid: .head.sha, baseRefName: .base.ref, baseRefOid: .base.sha, changedFiles: .changed_files}"]
    }

    static func checksArguments(repository: String, sha: String) -> [String] {
        GitHub.CLI.graphQL(checksQuery, strings: GitHub.CLI.repositoryVariables(repository) + [("oid", sha)])
    }

    static func compareArguments(repository: String, base: String, head: String, includeFiles: Bool = false) -> [String] {
        let diff = includeFiles
            ? ", head: .commits[-1].sha, merge_base: .merge_base_commit.sha, files: (.files | map({filename, previous_filename, status}))"
            : ""
        return ["api", "--hostname", GitHub.host, "repos/\(repository)/compare/\(pathComponent(base))...\(pathComponent(head))",
                "--jq", "{status, ahead_by, behind_by, base_commit: .base_commit.sha\(diff)}"]
    }

    /// REST, not GraphQL: only REST names `web-flow` as the committer of a
    /// commit GitHub made.
    static func commitArguments(repository: String, sha: String) -> [String] {
        ["api", "--hostname", GitHub.host, "repos/\(repository)/commits/\(pathComponent(sha))",
         "--jq", "{sha, committer: .committer.login, parents: [.parents[].sha], tree: .commit.tree.sha}"]
    }

    /// REST, every page: drafts and pull requests into other branches too.
    static func openHeadsArguments(repository: String) -> [String] {
        ["api", "--hostname", GitHub.host, "--paginate", "repos/\(repository)/pulls?state=open&per_page=100",
         "--jq", #".[] | "\(.number) \(.head.sha)""#]
    }

    static let viewerArguments = ["api", "--hostname", GitHub.host, "user", "--jq", "{id, login, name}"]

    /// An Actions job has its check run's id.
    static func jobArguments(repository: String, job: Int) -> [String] {
        ["api", "--hostname", GitHub.host, "repos/\(repository)/actions/jobs/\(job)",
         "--jq", #"{conclusion, steps: (.steps | length), runner: ((.runner_id // 0) != 0 or (.runner_name // "") != "")}"#]
    }

    /// Its failure annotations: GitHub's own word on a job it cancelled.
    static func annotationsArguments(repository: String, checkRun: Int) -> [String] {
        ["api", "--hostname", GitHub.host, "repos/\(repository)/check-runs/\(checkRun)/annotations?per_page=100",
         "--jq", #"[.[] | select(.annotation_level == "failure") | .message]"#]
    }

    /// The runs on the base whatever their event (a manual dispatch shares
    /// the nightly's concurrency group), or the push runs of a merge commit.
    static func runArguments(repository: String, workflow: String, branch: String, pushCommit: String?) -> [String] {
        var arguments = ["run", "list", "--repo", "\(GitHub.host)/\(repository)", "--workflow", workflow, "--branch", branch]
        if let pushCommit {
            arguments += ["--event", "push", "--commit", pushCommit, "--limit", "10"]
        } else {
            arguments += ["--limit", "50"]
        }
        return arguments + ["--json", GitHub.WorkflowRun.fields]
    }

    /// Never `--admin`, `--delete-branch`, `--rebase` or `--auto`; a merge
    /// and a branch update always carry the SHA they were decided on.
    static func mutationArguments(_ mutation: MergeQueue.Mutation, repository: String) -> [String] {
        switch mutation {
        case .updateBranch(let number, let head):
            return ["api", "--hostname", GitHub.host, "--method", "PUT", "repos/\(repository)/pulls/\(number)/update-branch",
                    "-f", "expected_head_sha=\(head)"]
        case .rerun(let runID):
            return ["run", "rerun", "\(runID)", "--repo", "\(GitHub.host)/\(repository)", "--failed"]
        case .merge(let number, let head, let method):
            return ["pr", "merge", "\(number)", "--repo", "\(GitHub.host)/\(repository)", "--\(method.rawValue)",
                    "--match-head-commit", head]
        case .disarmAutoMerge(let number):
            return ["pr", "merge", "\(number)", "--repo", "\(GitHub.host)/\(repository)", "--disable-auto"]
        case .publishTrain(let branch, let commit):
            // git's arguments, the only ones here that aren't gh's.
            return MergeQueue.Composer.publishArguments(branch: branch, commit: commit, remote: MergeQueue.Composer.remote(repository))
        case .openPullRequest(let base, let head, let title, let body):
            return ["api", "--hostname", GitHub.host, "--method", "POST", "repos/\(repository)/pulls",
                    "-f", "base=\(base)", "-f", "head=\(head)", "-f", "title=\(title)", "-f", "body=\(body)"]
        case .closePullRequest(let number):
            return ["api", "--hostname", GitHub.host, "--method", "PATCH", "repos/\(repository)/pulls/\(number)", "-f", "state=closed"]
        case .deleteBranch(let name):
            return ["api", "--hostname", GitHub.host, "--method", "DELETE", "repos/\(repository)/git/refs/heads/\(name)"]
        case .addLabel(let number, let label):
            return ["api", "--hostname", GitHub.host, "--method", "POST", "repos/\(repository)/issues/\(number)/labels",
                    "-f", "labels[]=\(label)"]
        }
    }

    /// GraphQL: a branch name with a `/` needs no escaping, and a missing
    /// branch reads `null` rather than failing.
    static func branchArguments(repository: String, branch: String) -> [String] {
        GitHub.CLI.graphQL(branchQuery, strings: GitHub.CLI.repositoryVariables(repository) + [("ref", "refs/heads/\(branch)")])
    }

    static func pullRequestsArguments(repository: String, head: String) -> [String] {
        GitHub.CLI.graphQL(pullRequestsQuery, strings: GitHub.CLI.repositoryVariables(repository) + [("head", head)])
    }

    static let branchQuery = """
    query($owner: String!, $name: String!, $ref: String!) {
      repository(owner: $owner, name: $name) { ref(qualifiedName: $ref) { target { oid } } }
    }
    """

    static let pullRequestsQuery = """
    query($owner: String!, $name: String!, $head: String!) {
      repository(owner: $owner, name: $name) {
        pullRequests(headRefName: $head, first: 5, orderBy: {field: CREATED_AT, direction: DESC}) {
          nodes { \(pullRequestFields) }
        }
      }
    }
    """

    static let pullRequestFields = """
    number state isDraft url headRefName headRefOid baseRefName baseRefOid baseRef { target { oid } } \
    headRepository { name owner { login } } \
    mergeable isInMergeQueue \
    autoMergeRequest { enabledAt } \
    mergeCommit { oid parents(first: 2) { nodes { oid } } }
    """

    static let pullRequestQuery = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) { \(pullRequestFields) }
      }
    }
    """

    /// A rename out of `.github/workflows/` shows under its new path only:
    /// GraphQL gives no previous path.
    static let pullRequestDetailsQuery = """
    query($owner: String!, $name: String!, $number: Int!, $after: String) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) {
          number title headRefOid baseRefName baseRefOid baseRef { target { oid } } changedFiles
          files(first: \(MergeQueue.PullRequestDetails.maxFiles), after: $after) {
            pageInfo { hasNextPage endCursor } nodes { path changeType }
          }
        }
      }
    }
    """

    /// The latest check run of each check (`LATEST`), with its workflow
    /// and run; more than one page of either fails closed.
    static let checksQuery = """
    query($owner: String!, $name: String!, $oid: GitObjectID!) {
      rateLimit { remaining resetAt }
      repository(owner: $owner, name: $name) {
        object(oid: $oid) {
          ... on Commit {
            checkSuites(first: 50) {
              pageInfo { hasNextPage }
              nodes {
                app { slug }
                workflowRun { databaseId workflow { databaseId name } }
                checkRuns(first: 100, filterBy: {checkType: LATEST}) {
                  pageInfo { hasNextPage }
                  nodes { databaseId name status conclusion }
                }
              }
            }
            status { contexts { context state } }
          }
        }
      }
    }
    """

    static let mergeQueueQuery = """
    query($owner: String!, $name: String!, $branch: String!) {
      repository(owner: $owner, name: $name) { mergeQueue(branch: $branch) { id } }
    }
    """
}
