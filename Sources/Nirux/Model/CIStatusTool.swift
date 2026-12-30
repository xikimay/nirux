import Foundation

/// `ci_status`, for every agent Nirux starts: where a pull request's checks
/// or a GitHub Actions run stand and, for a failed run of the repository,
/// what its log says, read with CITriage's parser. The MCP server answers it
/// with `gh` in the agent's folder: read-only, no model. What GitHub returns
/// is untrusted: it goes back as the tool's text only, its invisible
/// characters shown as code points.
enum CIStatusTool {
    static let name = "ci_status"
    /// Seconds one call may take, its reads included: a script of Claude
    /// Code's loses the answer of a call still running after 600.
    static let callTime: TimeInterval = 590
    /// Seconds: leaves the reads after it the rest of `callTime`.
    static let maxWait = 540
    static let pollInterval: TimeInterval = 30
    /// How long a wait gives GitHub to show a push: checks that haven't
    /// appeared, or a head that isn't the checkout's yet, may never come.
    static let settleTime: TimeInterval = 60
    /// Seconds after the wait in which a failed run's reads may start: one
    /// started then ends within its own timeout (90 s for a log).
    static let readTime: TimeInterval = 90
    /// Failed runs whose log one call reads.
    static let maxRuns = 3
    static let maxLinesPerJob = 12
    static let maxLineLength = 300
    static let maxLength = 8_000

    struct Effects: Sendable {
        var gh: GitHub.CLI.Runner
        /// A folder's checkout: its branch, HEAD and the repository it pushes to.
        var checkout: @Sendable (String) -> GitContext?
        /// Whether a commit is a folder's HEAD or one of its ancestors; nil
        /// when git doesn't have it.
        var holds: @Sendable (_ folder: String, _ commit: String) -> Bool?
        /// The commit a branch was last pushed as.
        var pushed: @Sendable (_ folder: String, _ branch: String) -> String?
        /// The repositories the remotes of the agent's folder, and of its
        /// space's repositories, name, and those gh takes as their base.
        var remotes: @Sendable (NiruxMCPServer.Context) -> [GitHubRepository]
        var sleep: @Sendable (TimeInterval) -> Void
        var now: @Sendable () -> TimeInterval
        /// The wall clock, which dates a run's end.
        var date: @Sendable () -> TimeInterval

        static let live = Effects(
            gh: GitHub.CLI.installed, checkout: { GitDetect.context(at: $0) },
            holds: { folder, commit in
                switch git(["merge-base", "--is-ancestor", commit, "HEAD"], in: folder)?.terminationStatus {
                case 0?: true
                case 1?: false
                default: nil
                }
            },
            pushed: { lastPush(in: $0, of: $1) }, remotes: { spaceRemotes($0) },
            sleep: { Thread.sleep(forTimeInterval: $0) }, now: { ProcessInfo.processInfo.systemUptime },
            date: { Date().timeIntervalSince1970 }
        )

        /// The same, each read of GitHub cut at `end`.
        func ending(by end: TimeInterval) -> Effects {
            var bounded = self
            bounded.gh = { [gh, now] call in
                let left = end - now()
                guard left < call.timeout else { return gh(call) }
                var cut = call
                cut.timeout = left
                return gh(cut).mapError { failure in
                    now() < end ? failure : .noAnswer("no time was left in this call, call ci_status again without wait")
                }
            }
            return bounded
        }
    }

    private static func git(_ arguments: [String], in folder: String) -> BoundedProcessResult? {
        BoundedProcess.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/git"), arguments: arguments,
            currentDirectoryURL: URL(fileURLWithPath: folder), environment: GitDetect.readOnlyEnvironment, timeout: 10
        )
    }

    /// The branch's remote-tracking ref on the remote it pushes to: a push
    /// updates it, with -u or without (`@{push}` needs an upstream).
    private static func lastPush(in folder: String, of branch: String) -> String? {
        func output(_ arguments: [String]) -> String? {
            git(arguments, in: folder).flatMap { $0.terminationStatus == 0 ? $0 : nil }
                .map { String(decoding: $0.standardOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        guard let remote = output(["for-each-ref", "--format=%(push:remotename)", "refs/heads/" + branch]),
              !remote.isEmpty, remote != "." else { return nil }
        return output(["rev-parse", "--verify", "--quiet", "refs/remotes/\(remote)/\(branch)^{commit}"])?.lowercased()
    }

    static func spaceRemotes(_ context: NiruxMCPServer.Context) -> [GitHubRepository] {
        let anchors = context.workspaceSpaceID.map { ProjectStore.anchors(ofSpace: $0, stateDirectory: context.stateDirectory) } ?? []
        let folders = [context.workingDirectory] + BoardSections.repositoryAnchors(anchors).compactMap(BoardSections.commonDir)
        return folders.flatMap { folder in
            let listing = WorktreeCleanup.git(["remote", "-v"], in: folder, tools: .installed, timeout: 10)
            let base: GitHubRepository? = if case .gitHub(let repository, _) = GitHubBaseRemote.read(at: folder) {
                GitHubRepository(remoteURL: "https://\(GitHub.host)/\(repository)")
            } else { nil }
            return (listing.status == 0 ? ProjectBoard.parseRemotes(listing.stdout) : []) + (base.map { [$0] } ?? [])
        }.map { SSHHostAlias.resolve($0.host) == true ? GitHubRepository(owner: $0.owner, name: $0.name) : $0 }
    }

    static var definition: [String: Any] {
        [
            "name": name,
            "title": "Read CI: a pull request's checks, or a run",
            "description": """
                Where a pull request's checks stand, by their latest run: failed, cancelled (no verdict), running, \
                queued (no runner yet), pending, passed, skipped. If a separate run skipped every reported job, you \
                also see the check it would hide. For a failed GitHub Actions run of the repository, once the \
                whole run is over: the failing tests and errors its log names (file:line message), or why a job ran \
                no step (no runner took it). Your branch's pull request unless you name another, or \
                any GitHub Actions run with run: a nightly, a workflow you started. \
                Don't wait for CI awake (gh pr checks --watch, gh run watch, a sleep loop, this tool again and again): with \
                wait, the call answers at once: Nirux takes the wait over, or says why it can't. Taken over, end your turn, and one \
                line comes to your prompt when the checks or the run end, passed or failed.
                """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "pull_request": [
                        "type": "string",
                        "description": "A pull request of a repository of your space: its url, or its number in this repository. Default: your branch's."
                    ],
                    "run": [
                        "type": "string",
                        "description": "Instead of a pull request, a GitHub Actions run of a repository of your space: its url "
                            + "(gh workflow run prints it), or its id in this repository (gh run list)."
                    ],
                    "wait": [
                        "type": "integer", "minimum": 0, "maximum": maxWait,
                        "description": "Above 0, Nirux tells you when the pending checks or the run end. Outside Nirux's terminals, or while Nirux doesn't answer, "
                            + "the call itself waits, at most this many seconds (\(maxWait) at most). Default 0: read once."
                    ]
                ],
                "additionalProperties": false
            ],
            "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": true]
        ]
    }

    private struct Refusal: Error {
        let text: String
    }

    static func call(_ arguments: [String: Any], context: NiruxMCPServer.Context, effects: Effects = .live) -> NiruxMCPServer.ToolResult {
        func refused(_ text: String) -> NiruxMCPServer.ToolResult { .init(text: text, isError: true) }
        guard arguments.keys.allSatisfy(["pull_request", "run", "wait"].contains) else {
            return refused("Only pull_request, run and wait are accepted.")
        }
        let given = arguments.filter { !($0.value is NSNull) }
        guard let wait = given["wait"].map(wholeNumber) ?? 0, (0...maxWait).contains(wait) else {
            return refused("wait must be a whole number of seconds, from 0 to \(maxWait).")
        }

        let start = effects.now()
        let effects = effects.ending(by: start + callTime)
        let folder = context.workingDirectory
        if let run = given["run"] {
            guard given["pull_request"] == nil else { return refused("Pass run or pull_request, not both.") }
            guard let named = Named(run, url: { CIFailure.run(checkURL: $0).map { ($0.repository, $0.id) } }) else {
                return refused("run must be a GitHub Actions run's url, or its id.")
            }
            return answer(callRun(named, wait: wait, start: start, context: context, effects: effects))
        }
        let named = given["pull_request"].flatMap { Named($0, url: CIFailure.pullRequest(url:)) }
        guard named != nil || given["pull_request"] == nil else { return refused("pull_request must be a pull request's url, or its number.") }
        if let refusal = named?.repository.flatMap({ elsewhere($0, context: context, effects: effects) }) { return refused(refusal.text) }
        let checkout = effects.checkout(folder)
        let first: Found
        switch named.map({ view($0, checkout: checkout, in: folder, gh: effects.gh) }) ?? own(checkout, in: folder, gh: effects.gh) {
        case .success(let found): first = found
        case .failure(let refusal): return refused(refusal.text)
        }
        // Only the checkout's own pull request waits on its pushes.
        let localHead = first.isCheckouts ? checkout?.identity.head?.lowercased() : nil
        let gap = { (pullRequest: PRInfo) in
            headGap(localHead, pullRequest, pushed: { checkout?.branchName.flatMap { effects.pushed(folder, $0) } }, holds: { effects.holds(folder, $0) })
        }
        let waited = Self.wait(wait, for: first.pullRequest, since: start, effects: effects) { pullRequest, elapsed in
            isAwaited(pullRequest, settling: elapsed < settleTime, gap: gap)
        } handOver: { pullRequest in
            let head = if case .pushed(let pushed)? = gap(pullRequest) { pushed } else { pullRequest.headRefOid }
            return tellApp(["url": pullRequest.url, "head": head, "shownHead": pullRequest.headRefOid], context: context)
        } readAgain: { pullRequest in
            view(Named(number: pullRequest.number, repository: named?.repository), checkout: checkout, in: folder, gh: effects.gh).map(\.pullRequest)
        }
        return answer(.success(report(waited, gap: gap(waited.last), effects: effects)))
    }

    private static func wholeNumber(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    private static func answer(_ text: Result<String, Refusal>) -> NiruxMCPServer.ToolResult {
        switch text {
        case .success(let text): .init(text: text.count > maxLength ? String(text.prefix(maxLength)) + "\n… (cut)" : text, isError: false)
        case .failure(let refusal): .init(text: refusal.text, isError: true)
        }
    }

    // MARK: - The wait

    /// What a wait ended on.
    struct Waited<Read> {
        /// The last read GitHub answered.
        var last: Read
        /// What Nirux says of the wait: that it took it over, or why it won't.
        var said: String?
        /// Seconds the call itself waited; nil when it wasn't asked to.
        var seconds: Int?
        /// The reads after `last` that failed: its age in seconds, and why.
        var stale: (age: Int, failure: String)?
        /// When the call may start no other read.
        var readsEnd: TimeInterval
    }

    /// Hands a wait that `goesOn` over to Nirux; until it answers, reads
    /// again while the wait goes on, for `seconds` at most.
    private static func wait<Read>(
        _ seconds: Int, for first: Read, since start: TimeInterval, effects: Effects,
        while goesOn: (Read, _ elapsed: TimeInterval) -> Bool, handOver: (Read) -> String?, readAgain: (Read) -> Result<Read, Refusal>
    ) -> Waited<Read> {
        var elapsed: TimeInterval { effects.now() - start }
        var (last, readAt, failure) = (first, TimeInterval(0), String?.none)
        var said = seconds > 0 && goesOn(first, 0) ? handOver(first) : nil
        while said == nil, elapsed < TimeInterval(seconds), goesOn(last, elapsed) {
            effects.sleep(min(pollInterval, TimeInterval(seconds) - elapsed))
            switch readAgain(last) {
            case .success(let next): (last, readAt, failure) = (next, elapsed, nil)
            case .failure(let refusal): failure = refusal.text
            }
            if elapsed < TimeInterval(seconds), goesOn(last, elapsed) { said = handOver(last) }
        }
        return Waited(
            last: last, said: said, seconds: seconds > 0 ? Int(elapsed.rounded()) : nil,
            stale: failure.map { (age: Int((elapsed - readAt).rounded()), failure: $0) },
            readsEnd: min(effects.now() + readTime, start + callTime)
        )
    }

    // MARK: - What an agent names

    /// A pull request or a run as an agent names it: by url, or by its
    /// number in its repository.
    private struct Named {
        let number: Int
        /// `host/owner/name`; nil for the folder's, as gh finds it.
        let repository: String?

        init(number: Int, repository: String?) {
            (self.number, self.repository) = (number, repository)
        }

        init?(_ value: Any, url: (String) -> (repository: String, number: Int)?) {
            if let named = (value as? String).flatMap(url) {
                self.init(number: named.number, repository: named.repository)
            } else if let number = (value as? String).map({ Int($0) }) ?? wholeNumber(value), number > 0 {
                self.init(number: number, repository: nil)
            } else {
                return nil
            }
        }
    }

    /// gh reads with the user's account, outside the agent's sandbox. A
    /// remote may still have the name its repository had before.
    private static func elsewhere(_ repository: String, context: NiruxMCPServer.Context, effects: Effects) -> Refusal? {
        let remotes = effects.remotes(context)
        if let named = GitHubRepository(remoteURL: "https://" + repository),
           remotes.contains(named) || Set(remotes).contains(where: { $0.host == named.host && currentName(of: $0, gh: effects.gh) == named }) {
            return nil
        }
        return Refusal(text: "\(repository) is no remote of your folder or of a repository of your space: Nirux reads GitHub with "
            + "the user's account, so it opens no other repository for an agent.")
    }

    // MARK: - A run

    private static func callRun(
        _ named: Named, wait: Int, start: TimeInterval, context: NiruxMCPServer.Context, effects: Effects
    ) -> Result<String, Refusal> {
        func elsewhere(_ repository: String) -> Refusal? { Self.elsewhere(repository, context: context, effects: effects) }
        func read(_ id: Int, in repository: String?) -> Result<RunRead, Refusal> {
            output(RunRead.arguments(id: id, repository: repository), in: context.workingDirectory, gh: effects.gh)
                .flatMap { RunRead(fromRunView: $0).map(Result.success) ?? .failure(unreadable) }
        }
        if let refusal = named.repository.flatMap(elsewhere) { return .failure(refusal) }
        return read(named.number, in: named.repository).flatMap { first in
            // An id's repository is known once read.
            if named.repository == nil, let refusal = elsewhere(first.run.repository) { return .failure(refusal) }
            let waited = Self.wait(wait, for: first, since: start, effects: effects) { run, _ in
                !run.isOver(at: effects.date(), askedAt: 0)
            } handOver: { run in
                tellApp(["run": run.run.url, "head": run.facts.headSha], context: context)
            } readAgain: { run in
                read(run.run.id, in: run.run.repository)
            }
            return .success(report(waited, effects: effects))
        }
    }

    private static func currentName(of repository: GitHubRepository, gh: GitHub.CLI.Runner) -> GitHubRepository? {
        let arguments = ["api", "repos/\(repository.ownerAndName)", "--hostname", repository.host, "--jq", ".html_url"]
        return (try? gh(.init(arguments)).flatMap(\.result).get()).flatMap { answer in
            GitHubRepository(remoteURL: String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Hands the wait to the running Nirux (`noteChecksAsk`): what it
    /// answers, taken or refused; nil for an agent outside Nirux, or while
    /// Nirux is closed, busy or starting.
    private static func tellApp(_ arguments: [String: String?], context: NiruxMCPServer.Context) -> String? {
        guard context.isLead || context.isWorkspaceAgent,
              case .answered(let response)? = NiruxMCPServer.send(name, arguments.compactMapValues { $0 }, context: context),
              !response.isPassing else { return nil }
        return response.isError ? "Nirux didn't take the wait over, so no line will come: \(response.text) Don't wait awake: go on with other "
            + "work and read them once later, or end your turn and say what is pending." : response.text
    }

    /// A pull request, and whether it is the checkout's branch's.
    private typealias Found = (pullRequest: PRInfo, isCheckouts: Bool)

    static let fields = PRDetect.pullRequestFields + ",headRefName"

    /// The checkout's branch's open pull request, from its repository (as
    /// `PRDetect` finds it): a fork's branch may have the same name.
    private static func own(_ checkout: GitContext?, in folder: String, gh: GitHub.CLI.Runner) -> Result<Found, Refusal> {
        guard let checkout, let branch = checkout.branchName else {
            return .failure(Refusal(text: "Your folder isn't on a branch: pass pull_request."))
        }
        guard let repository = checkout.upstreamRepository else {
            return .failure(Refusal(text: "Your branch \(visible(branch)) pushes to no GitHub repository yet: push it with git push -u, or pass pull_request."))
        }
        let arguments = ["pr", "list", "--head", branch, "--state", "open", "--json", fields, "--limit", "100"]
        return json(arguments, in: folder, gh: gh).flatMap { json in
            guard let candidates = json as? [[String: Any]] else { return .failure(unreadable) }
            let found = candidates.filter { isOf(checkout, $0) }.compactMap(pullRequest(from:))
                .filter { $0.state == .open }.max { $0.number < $1.number }
            return found.map { .success(($0, true)) } ?? .failure(Refusal(
                text: "No open pull request for \(visible(branch)) in \(repository.owner)/\(repository.name): open one, or pass pull_request."
            ))
        }
    }

    private static func view(_ named: Named, checkout: GitContext?, in folder: String, gh: GitHub.CLI.Runner) -> Result<Found, Refusal> {
        let reference = named.repository.map { "https://\($0)/pull/\(named.number)" } ?? String(named.number)
        return json(["pr", "view", reference, "--json", fields], in: folder, gh: gh).flatMap { json in
            guard let candidate = json as? [String: Any], let info = pullRequest(from: candidate) else { return .failure(unreadable) }
            return .success((info, isOf(checkout, candidate)))
        }
    }

    private static func pullRequest(from candidate: [String: Any]) -> PRInfo? {
        PRDetect.pullRequestInfo(from: candidate) { reportedChecks($0, of: candidate) }
    }

    static func reportedChecks(_ checks: [GitHub.Check], of candidate: [String: Any]) -> [GitHub.Check] {
        guard GitHub.objectID(candidate["headRefOid"]) != nil, let url = candidate["url"] as? String,
              let repository = CIFailure.pullRequest(url: url)?.repository else { return GitHub.latest(checks) }
        return reportedChecks(checks, repository: repository.lowercased())
    }

    /// A label can start a separate run that skips every job. The rollup
    /// doesn't say why, so show both runs if the skip is newer or the order
    /// is unclear. A skip in a run that did work still replaces older results.
    private static func reportedChecks(_ checks: [GitHub.Check], repository: String) -> [GitHub.Check] {
        let latest = GitHub.latest(checks)
        guard checks.contains(where: { $0.result == .skipped }) else { return latest }
        func runID(_ check: GitHub.Check) -> Int? {
            guard let run = run(of: check), run.repository.lowercased() == repository else { return nil }
            return run.id
        }
        let runs = Dictionary(grouping: checks, by: runID)
        let skipped = Set(runs.filter { id, jobs in id != nil && jobs.allSatisfy { $0.result == .skipped } }.values.joined())
        guard !skipped.isEmpty else { return latest }

        func byKey(_ group: [GitHub.Check]) -> [String: GitHub.Check] {
            Dictionary(uniqueKeysWithValues: GitHub.latest(group).map { ($0.rollupKey, $0) })
        }
        let skips = byKey(checks.filter(skipped.contains))
        let regular = byKey(checks.filter { !skipped.contains($0) })
        return latest.flatMap { check -> [GitHub.Check] in
            guard check.qualifiedName != nil, let skip = skips[check.rollupKey], let job = regular[check.rollupKey],
                  job.result != .skipped, runID(job) != nil else { return [check] }
            if let start = GitHub.startTime(job.startedAt), let skippedAt = GitHub.startTime(skip.startedAt), start > skippedAt {
                return [job]
            }
            return [job, skip]
        }
    }

    private static func isOf(_ checkout: GitContext?, _ candidate: [String: Any]) -> Bool {
        guard let branch = checkout?.branchName, let repository = checkout?.upstreamRepository else { return false }
        return candidate["headRefName"] as? String == branch && PRDetect.repository(for: candidate) == repository
    }

    private static let unreadable = Refusal(text: "gh's answer can't be read.")

    private static func json(_ arguments: [String], in folder: String, gh: GitHub.CLI.Runner) -> Result<Any, Refusal> {
        output(arguments, in: folder, gh: gh).flatMap { data in
            (try? JSONSerialization.jsonObject(with: data)).map { .success($0) } ?? .failure(unreadable)
        }
    }

    private static func output(_ arguments: [String], in folder: String, gh: GitHub.CLI.Runner) -> Result<Data, Refusal> {
        switch gh(.init(arguments, in: URL(fileURLWithPath: folder))).flatMap(\.result) {
        case .success(let data):
            return .success(data)
        case .failure(.ghMissing):
            return .failure(Refusal(text: "\(GitHub.CLI.missing): Nirux can't read the checks."))
        case .failure(let failure):
            return .failure(Refusal(text: "gh: " + visible(failure.message)))
        }
    }

    /// The checkout's HEAD where it isn't the pull request's head.
    enum HeadGap: Equatable {
        /// Pushed, and not on GitHub's pull request yet.
        case pushed(String)
        /// Past it, not pushed.
        case unpushed(String)
        /// Behind it or apart: GitHub's head moved on (Update branch), or the
        /// branch was rewritten and not pushed.
        case apart(String)
    }

    static func headGap(
        _ localHead: String?, _ pullRequest: PRInfo, pushed: () -> String?, holds: (String) -> Bool?
    ) -> HeadGap? {
        guard let localHead, let pullRequestHead = pullRequest.headRefOid?.lowercased(), localHead != pullRequestHead else { return nil }
        let held = CITriage.isCommitName(pullRequestHead) ? holds(pullRequestHead) : nil
        // GitHub lags behind a push when its head is one the checkout has; a
        // head it doesn't have is GitHub's own move.
        if held != nil, pushed() == localHead { return .pushed(localHead) }
        return held == true ? .unpushed(localHead) : .apart(localHead)
    }

    /// Whether a wait goes on: a check runs or waits for a runner, or, while
    /// it settles, GitHub shows no check yet or not the checkout's push.
    static func isAwaited(_ pullRequest: PRInfo, settling: Bool, gap: (PRInfo) -> HeadGap?) -> Bool {
        guard pullRequest.state == .open else { return false }
        if pullRequest.checks.contains(where: { Standing.awaited.contains(standing(of: $0)) }) { return true }
        guard settling else { return false }
        if pullRequest.checks.isEmpty { return true }
        if case .pushed = gap(pullRequest) { return true }
        return false
    }

    // MARK: - Where each check stands

    enum Standing: CaseIterable {
        case failed, cancelled, running, queued, waiting, pending, passed, skipped

        /// What a wait waits for: an approval may take hours.
        static let awaited: Set<Standing> = [.running, .queued, .pending]

        var title: String {
            switch self {
            case .failed: "Failed"
            case .cancelled: "Cancelled (no verdict)"
            case .running: "Running"
            case .queued: "Queued (no runner yet)"
            case .waiting: "Waiting for an approval"
            case .pending: "Pending"
            case .passed: "Passed"
            case .skipped: "Skipped or neutral"
            }
        }

        /// As the summary counts it.
        var word: String {
            switch self {
            case .failed: "failed"
            case .cancelled: "cancelled"
            case .running: "running"
            case .queued: "queued"
            case .waiting: "awaiting approval"
            case .pending: "pending"
            case .passed: "passed"
            case .skipped: "skipped"
            }
        }
    }

    /// A pending check run's GitHub status tells running from not started;
    /// a commit status has none of them.
    static func standing(of check: GitHub.Check) -> Standing {
        switch check.result {
        case .failure: return check.conclusion == "CANCELLED" ? .cancelled : .failed
        case .success: return .passed
        case .skipped, .neutral: return .skipped
        case .pending:
            switch check.status?.uppercased() {
            case "IN_PROGRESS": return .running
            case "QUEUED", "REQUESTED": return .queued
            case "WAITING": return .waiting
            default: return .pending
            }
        }
    }

    // MARK: - The report

    /// "PR #7 (open) at abc1234: 1 failed, 12 passed."
    static func summary(_ pullRequest: PRInfo) -> String {
        let draft = pullRequest.isDraft ? ", draft" : ""
        return "PR #\(pullRequest.number) (\(pullRequest.state.word)\(draft)) at \(short(pullRequest.headRefOid)): "
            + (counts(pullRequest.checks + pullRequest.hiddenChecks) ?? "no checks yet") + "."
    }

    /// "Run 7 (attempt 2) at abc1234: failed. Jobs: 1 failed, 2 passed."
    static func summary(_ run: RunRead) -> String {
        "Run \(run.run.id)\(run.facts.attempt > 1 ? " (attempt \(run.facts.attempt))" : "") at \(short(run.facts.headSha)): \(run.standing.word). "
            + (counts(run.jobs).map { "Jobs: \($0)." } ?? (run.facts.isCompleted ? "No job ran." : "No job yet."))
    }

    private static func counts(_ checks: [GitHub.Check]) -> String? {
        let standings = checks.map(standing)
        let counts = Standing.allCases.compactMap { standing in
            let count = standings.filter { $0 == standing }.count
            return count == 0 ? nil : "\(count) \(standing.word)"
        }
        return counts.isEmpty ? nil : counts.joined(separator: ", ")
    }

    private static func report(_ waited: Waited<PRInfo>, gap: HeadGap?, effects: Effects) -> String {
        let pullRequest = waited.last
        let note = switch gap {
        case .pushed(let head)?: "GitHub doesn't show your push of \(short(head)) on the pull request yet: these checks don't test it."
        case .unpushed(let head)?: "Your checkout's HEAD \(short(head)) is past the pull request's head: push it."
        case .apart(let head)?: "Your checkout's HEAD is \(short(head)), not the pull request's head: these checks don't test it."
        case nil: String?.none
        }
        return report(
            waited, summary: summary(pullRequest), note: note, checks: pullRequest.checks, head: pullRequest.headRefOid,
            repository: CIFailure.pullRequest(url: pullRequest.url)?.repository ?? "",
            going: Set(pullRequest.checks.filter { $0.result == .pending }.compactMap(run(of:))),
            isPending: pullRequest.checks.contains { Standing.awaited.contains(standing(of: $0)) }, effects: effects
        )
    }

    private static func report(_ waited: Waited<RunRead>, effects: Effects) -> String {
        let run = waited.last
        let isOver = run.isOver(at: effects.date(), askedAt: 0)
        let note = switch run.standing {
        case .waiting: "It needs an approval, which may take days: Nirux doesn't wait for it. "
            + "Once it has one, call ci_status with run \(run.run.url) and wait."
        case .failed where !isOver, .cancelled where !isOver: "No job failed once started: it may run again in the next 3 minutes."
        default: String?.none
        }
        return report(
            waited, summary: summary(run), note: note, checks: run.jobs, head: run.facts.headSha, repository: run.run.repository,
            going: run.facts.isCompleted ? [] : [run.run], isPending: !isOver, effects: effects
        )
    }

    private static func report<Read>(
        _ waited: Waited<Read>, summary: String, note: String?, checks: [GitHub.Check], head: String?, repository: String,
        going: Set<CIFailure.Run>, isPending: Bool, effects: Effects
    ) -> String {
        let standings = checks.map { (check: $0, standing: standing(of: $0)) }
        var lines = [summary] + (waited.said.map { [$0] } ?? [])
        if let stale = waited.stale {
            lines.append("Reading GitHub again failed (\(stale.failure)): this is what it said \(stale.age) s ago.")
        }
        if let note { lines.append(note) }
        let hasTime = { effects.now() < waited.readsEnd }
        var readings: [CIFailure.Run: Result<RunReading, Refusal>] = [:]
        for run in failedRuns(checks, in: repository, besides: going) where hasTime() {
            readings[run] = read(run, headSHA: head, gh: effects.gh, hasTime: hasTime)
        }
        for standing in [Standing.failed, .cancelled] {
            let red = standings.filter { $0.standing == standing }.map(\.check)
            guard !red.isEmpty else { continue }
            lines.append(standing.title + ":")
            for check in red {
                lines.append("- " + displayName(check) + detail(of: check, standing: standing, in: repository, going: going, readings: readings))
            }
        }
        let paired = Dictionary(grouping: checks, by: \.rollupKey).filter { $0.value.count > 1 }.keys
        for standing in Standing.allCases where ![Standing.failed, .cancelled].contains(standing) {
            let names = standings.filter { $0.standing == standing }.map {
                displayName($0.check, showRun: paired.contains($0.check.rollupKey))
            }
            if !names.isEmpty { lines.append(standing.title + ": " + names.joined(separator: ", ")) }
        }
        if waited.said == nil, isPending {
            lines.append(waited.seconds.map { "Still pending after \($0) s, and Nirux can't tell you when they end: call ci_status again with wait to keep waiting." }
                ?? "Pass wait (seconds) to be told when they end.")
        }
        return lines.joined(separator: "\n")
    }

    /// The Actions runs of `repository` that failed checks belong to, once
    /// over (as `CIFailure.redChecks`): one of `going` has no log to read.
    private static func failedRuns(_ checks: [GitHub.Check], in repository: String, besides going: Set<CIFailure.Run>) -> [CIFailure.Run] {
        let red = [Standing.failed, .cancelled].flatMap { standing in checks.filter { self.standing(of: $0) == standing } }
        return Array(CIFailure.runs(of: red, inRepository: repository).filter { !going.contains($0) }.prefix(maxRuns))
    }

    private static func detail(
        of check: GitHub.Check, standing: Standing, in repository: String, going: Set<CIFailure.Run>,
        readings: [CIFailure.Run: Result<RunReading, Refusal>]
    ) -> String {
        guard let run = run(of: check), run.repository.lowercased() == repository.lowercased() else {
            return standing == .failed ? ": not a GitHub Actions run of this repository, so Nirux doesn't read it." : ""
        }
        guard let reading = readings[run] else {
            return going.contains(run) ? ": its run \(run.id) is still going; its log is read once the run is over."
                : ": run \(run.id), not read: a call reads \(maxRuns) runs, in \(Int(readTime)) s at most."
        }
        switch reading {
        case .failure(let refusal):
            return ": run \(run.id) couldn't be read: \(refusal.text)"
        case .success(let reading):
            let lines = reading.jobs[check.name] ?? ["Not red in this attempt: a new one may be running."]
            return ": run \(run.id), attempt \(reading.attempt)" + (reading.note.map { " (\($0))" } ?? "")
                + lines.map { "\n    " + $0 }.joined()
        }
    }

    // MARK: - A failed run

    /// What a run's current attempt says of its red jobs, by job name.
    private struct RunReading {
        var attempt: Int
        /// When the run tested another commit than the pull request's head.
        var note: String?
        var jobs: [String: [String]] = [:]
    }

    private static func read(
        _ run: CIFailure.Run, headSHA: String?, gh: GitHub.CLI.Runner, hasTime: () -> Bool
    ) -> Result<RunReading, Refusal> {
        func read(_ arguments: [String], timeout: TimeInterval, maxBytes: Int) -> Result<Data, Refusal> {
            gh(.init(arguments, timeout: timeout, maxStandardOutputBytes: maxBytes)).flatMap(\.result)
                .mapError { Refusal(text: visible($0.message)) }
        }
        let facts: CITriage.RunFacts
        switch read(CITriageInvestigation.runViewArguments(run), timeout: 30, maxBytes: 1 << 20) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let data):
            guard let parsed = CITriage.runFacts(fromRunView: data) else { return .failure(Refusal(text: "gh's answer can't be read.")) }
            facts = parsed
        }
        let tested = facts.headSHA.lowercased()
        var reading = RunReading(attempt: facts.attempt, note: headSHA.flatMap { $0 == tested ? nil : "it tested \(short(tested)), not the head" })
        // A job that never ran, or was stopped, says why in its annotations.
        for job in facts.redJobs where job.stepCount == 0 || job.conclusion == "cancelled" {
            let annotations = (hasTime() ? CITriageInvestigation.annotationsArguments(run, job: job) : nil)
                .flatMap { try? read($0, timeout: 30, maxBytes: 1 << 20).get() }
                .map(CITriageInvestigation.annotations) ?? []
            reading.jobs[job.name] = [job.stepCount == 0
                ? CITriage.neverRanReason(annotations: annotations) ?? "It ran no step."
                : stopReason(annotations: annotations) ?? "It was stopped before it ended."]
        }
        let failed = facts.redJobs.filter { $0.stepCount > 0 && $0.conclusion != "cancelled" }
        guard !failed.isEmpty else { return .success(reading) }
        guard hasTime() else {
            for job in failed { reading.jobs[job.name] = ["Its log wasn't read: no time was left in this call."] }
            return .success(reading)
        }
        let logCommand = "gh run view \(run.id) --repo \(run.repository) --log-failed"
        switch read(CITriageInvestigation.failedLogArguments(run, attempt: facts.attempt), timeout: 90, maxBytes: CITriageInvestigation.maxLogBytes) {
        case .failure(let refusal):
            for job in failed { reading.jobs[job.name] = ["Its log couldn't be read: \(refusal.text)"] }
        case .success(let log):
            let findings = CITriageInvestigation.jobFindings(of: failed, in: CITriage.findings(inFailedLog: log))
            for (job, found) in zip(failed, findings) {
                let steps = job.failedSteps.isEmpty ? [] : ["Failed step: " + job.failedSteps.map(visible).joined(separator: ", ")]
                let errors = lines(of: found)
                reading.jobs[job.name] = steps + (errors.isEmpty ? ["No error Nirux can read in its log: \(logCommand) shows it."] : errors)
            }
        }
        return .success(reading)
    }

    /// Why a job that had started was cancelled, as its annotations say.
    /// `gh run view --log-failed` leaves a cancelled job's log out.
    static func stopReason(annotations: [String]) -> String? {
        if annotations.contains(where: { $0.contains("exceeded the maximum execution time") }) {
            return "It went past its time limit (timeout-minutes): a hang, or a slow runner."
        }
        if annotations.contains(where: { $0.contains("higher priority waiting request") }) {
            return "A newer run of its concurrency group took its place."
        }
        return nil
    }

    /// The findings of one job's log, at most `maxLinesPerJob` lines.
    static func lines(of findings: CITriage.LogFindings) -> [String] {
        var lines = findings.tests.map { test in
            test.name + (test.failures.first.map { ": \(CITriage.repositoryPath($0.file)):\($0.line): \($0.message)" } ?? ": failed")
        }
        let failed = Set(findings.tests.map(\.name))
        let unfinished = findings.unfinished.filter { !failed.contains($0) }
        if !unfinished.isEmpty { lines.append("Started and never ended (a crash or a hang): " + unfinished.prefix(4).joined(separator: ", ")) }
        lines += findings.compileErrors.map { "\($0.file):\($0.line): error: \($0.message)" }
        lines += findings.crashes.map { "\($0.file):\($0.line): \($0.message)" }
        lines += findings.downloadFailures
        lines += findings.signals.prefix(1).map { "A process exited on signal \($0)." }
        lines += findings.otherErrors.map { "error: \($0)" }
        let shown = lines.prefix(maxLinesPerJob).map { visible($0.count > maxLineLength ? $0.prefix(maxLineLength) + "…" : $0) }
        return lines.count > shown.count ? shown + ["… and \(lines.count - shown.count) more"] : shown
    }

    // MARK: - Helpers

    private static func run(of check: GitHub.Check) -> CIFailure.Run? {
        check.url.flatMap(CIFailure.run(checkURL:))
    }

    private static func displayName(_ check: GitHub.Check, showRun: Bool = false) -> String {
        let name = check.qualifiedName ?? check.name
        let shown = visible(name.count > maxLineLength ? name.prefix(maxLineLength) + "…" : name)
        guard showRun, let run = run(of: check) else { return shown }
        let note = check.result == .skipped ? ", all reported jobs skipped" : ""
        return "\(shown) (run \(run.id)\(note))"
    }

    private static func short(_ sha: String?) -> String {
        sha.map { String($0.prefix(7)) } ?? "an unknown commit"
    }

    /// Escapes, line breaks and other invisible characters as code points.
    private static func visible(_ text: String) -> String {
        BranchReview.visible(text)
    }
}
