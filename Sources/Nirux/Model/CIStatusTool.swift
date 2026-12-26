import Foundation

/// `ci_status`, for every agent Nirux starts: where a pull request's checks
/// stand and, for a failed GitHub Actions run of its repository, what its log
/// says, read with CITriage's parser. The MCP server answers it with `gh` in
/// the agent's folder: read-only, no model. What GitHub returns is untrusted:
/// it goes back as the tool's text only, its invisible characters shown as
/// code points.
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
        var sleep: @Sendable (TimeInterval) -> Void
        var now: @Sendable () -> TimeInterval

        static let live = Effects(
            gh: GitHub.CLI.installed, checkout: { GitDetect.context(at: $0) },
            holds: { folder, commit in
                switch git(["merge-base", "--is-ancestor", commit, "HEAD"], in: folder)?.terminationStatus {
                case 0?: true
                case 1?: false
                default: nil
                }
            },
            pushed: { lastPush(in: $0, of: $1) },
            sleep: { Thread.sleep(forTimeInterval: $0) }, now: { ProcessInfo.processInfo.systemUptime }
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

    static var definition: [String: Any] {
        [
            "name": name,
            "title": "Read a pull request's CI",
            "description": """
                Where a pull request's checks stand, by their latest run: failed, cancelled (no verdict), running, \
                queued (no runner yet), pending, passed, skipped. If a separate run skipped every reported job, you \
                also see the check it would hide. For a failed GitHub Actions run of the repository, once the \
                whole run is over: the failing tests and errors its log names (file:line message), or why a job ran \
                no step (no runner took it). Your branch's pull request unless you name another of this repository. \
                Don't wait for CI awake (gh pr checks --watch, gh run watch, a sleep loop, this tool again and again): with \
                wait, Nirux takes the wait over and the call answers at once. End your turn then, and one line comes to your \
                prompt when the checks end, passed or failed.
                """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "pull_request": [
                        "type": "integer", "minimum": 1,
                        "description": "A pull request's number in this repository. Default: your branch's."
                    ],
                    "wait": [
                        "type": "integer", "minimum": 0, "maximum": maxWait,
                        "description": "Above 0, Nirux tells you when the pending checks end. Where it can't, and when you ask again "
                            + "for the same commit, the call itself waits, at most this many seconds (\(maxWait) at most). "
                            + "Default 0: read once."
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
        guard arguments.keys.allSatisfy(["pull_request", "wait"].contains) else { return refused("Only pull_request and wait are accepted.") }
        var values: [String: Int] = [:]
        for (key, value) in arguments where !(value is NSNull) {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let whole = Int(exactly: number.doubleValue) else { return refused("\(key) must be a whole number.") }
            values[key] = whole
        }
        let number = values["pull_request"]
        if let number, number < 1 { return refused("pull_request must be a pull request's number.") }
        let wait = values["wait"] ?? 0
        guard (0...maxWait).contains(wait) else { return refused("wait must be from 0 to \(maxWait) seconds.") }

        let start = effects.now()
        let end = start + callTime
        let effects = effects.ending(by: end)
        var elapsed: TimeInterval { effects.now() - start }
        let folder = context.workingDirectory
        let checkout = effects.checkout(folder)
        let first: Found
        switch number.map({ view($0, checkout: checkout, in: folder, gh: effects.gh) }) ?? own(checkout, in: folder, gh: effects.gh) {
        case .success(let found): first = found
        case .failure(let refusal): return refused(refusal.text)
        }
        var pullRequest = first.pullRequest
        // Only the checkout's own pull request waits on its pushes.
        let localHead = first.isCheckouts ? checkout?.identity.head?.lowercased() : nil
        let gap = { (pullRequest: PRInfo) in
            headGap(localHead, pullRequest, pushed: { checkout?.branchName.flatMap { effects.pushed(folder, $0) } }, holds: { effects.holds(folder, $0) })
        }
        let calledAt = Date().timeIntervalSince1970
        let asked = ask(about: pullRequest, context: context)
        let head = if case .pushed(let pushed)? = gap(pullRequest) { pushed } else { pullRequest.headRefOid }
        var taken: String?
        if wait > 0, isAwaited(pullRequest, settling: true, gap: gap), let head, head != asked?.head {
            taken = tellApp([
                "url": pullRequest.url, "head": head, "shownHead": pullRequest.headRefOid,
                "branch": first.isCheckouts ? checkout?.branchName : nil
            ], context: context)
        }
        var readAt: TimeInterval = 0
        var failure: String?
        // Asked again, it waits for what Nirux waits for.
        let goesOn = { (pullRequest: PRInfo) in
            asked.map { $0.line(pullRequest, readAt: calledAt + readAt) == nil }
                ?? isAwaited(pullRequest, settling: elapsed < settleTime, gap: gap)
        }
        while taken == nil, elapsed < TimeInterval(wait), goesOn(pullRequest) {
            effects.sleep(min(pollInterval, TimeInterval(wait) - elapsed))
            switch view(pullRequest.number, checkout: checkout, in: folder, gh: effects.gh) {
            case .success(let next):
                (pullRequest, readAt, failure) = (next.pullRequest, elapsed, nil)
            case .failure(let refusal):
                failure = refusal.text
            }
        }
        if taken == nil, asked != nil {
            if goesOn(pullRequest) {
                taken = "Nirux still writes one line at your prompt when these checks end: end your turn, don't wait for them awake."
            } else {
                // Said here: not to be said again. Not past the call's limit.
                var context = context
                context.leadTimeout = 5
                _ = tellApp(["url": pullRequest.url], context: context)
            }
        }
        let text = report(
            pullRequest, gap: gap(pullRequest), taken: taken, waited: wait > 0 ? Int(elapsed.rounded()) : nil,
            stale: failure.map { (age: Int((elapsed - readAt).rounded()), failure: $0) },
            readsEnd: min(effects.now() + readTime, end), effects: effects
        )
        return .init(text: text.count > maxLength ? String(text.prefix(maxLength)) + "\n… (cut)" : text, isError: false)
    }

    /// Hands the wait to the running Nirux, or, without a head, takes it back
    /// (`noteChecksAsk`): what it answers; nil when it can't tell this agent.
    private static func tellApp(_ arguments: [String: String?], context: NiruxMCPServer.Context) -> String? {
        guard context.isLead || context.isWorkspaceAgent,
              case .answered(let response)? = NiruxMCPServer.send(name, arguments.compactMapValues { $0 }, context: context),
              !response.isError else { return nil }
        return response.text
    }

    /// What Nirux is to tell this agent of `pullRequest`.
    private static func ask(about pullRequest: PRInfo, context: NiruxMCPServer.Context) -> ChecksAsk? {
        PRFollowUpStore.load(from: context.stateDirectory.appendingPathComponent(PRFollowUpStore.fileName))
            .pullRequests[pullRequest.url]?.asks.first { $0.agentUUID == context.nonEmpty("NIRUX_AGENT_UUID") }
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

    private static func view(_ number: Int, checkout: GitContext?, in folder: String, gh: GitHub.CLI.Runner) -> Result<Found, Refusal> {
        json(["pr", "view", String(number), "--json", fields], in: folder, gh: gh).flatMap { json in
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
        switch gh(.init(arguments, in: URL(fileURLWithPath: folder))).flatMap(\.result) {
        case .success(let data):
            return (try? JSONSerialization.jsonObject(with: data)).map { .success($0) } ?? .failure(unreadable)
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
        let standings = (pullRequest.checks + pullRequest.hiddenChecks).map(standing)
        let counts = Standing.allCases.compactMap { standing in
            let count = standings.filter { $0 == standing }.count
            return count == 0 ? nil : "\(count) \(standing.word)"
        }
        let draft = pullRequest.isDraft ? ", draft" : ""
        return "PR #\(pullRequest.number) (\(pullRequest.state.word)\(draft)) at \(short(pullRequest.headRefOid)): "
            + (counts.isEmpty ? "no checks yet." : counts.joined(separator: ", ") + ".")
    }

    /// `taken`: what Nirux says of the wait it took over.
    static func report(
        _ pullRequest: PRInfo, gap: HeadGap?, taken: String?, waited: Int?, stale: (age: Int, failure: String)?, readsEnd: TimeInterval,
        effects: Effects
    ) -> String {
        let standings = pullRequest.checks.map { (check: $0, standing: standing(of: $0)) }
        var lines = [summary(pullRequest)] + (taken.map { [$0] } ?? [])
        if let stale {
            lines.append("Reading GitHub again failed (\(stale.failure)): this is what it said \(stale.age) s ago.")
        }
        switch gap {
        case .pushed(let head)?:
            lines.append("GitHub doesn't show your push of \(short(head)) on the pull request yet: these checks don't test it.")
        case .unpushed(let head)?:
            lines.append("Your checkout's HEAD \(short(head)) is past the pull request's head: push it.")
        case .apart(let head)?:
            lines.append("Your checkout's HEAD is \(short(head)), not the pull request's head: these checks don't test it.")
        case nil: break
        }
        let hasTime = { effects.now() < readsEnd }
        var readings: [CIFailure.Run: Result<RunReading, Refusal>] = [:]
        for run in failedRuns(pullRequest) where hasTime() {
            readings[run] = read(run, headSHA: pullRequest.headRefOid, gh: effects.gh, hasTime: hasTime)
        }
        for standing in [Standing.failed, .cancelled] {
            let checks = standings.filter { $0.standing == standing }.map(\.check)
            guard !checks.isEmpty else { continue }
            lines.append(standing.title + ":")
            for check in checks {
                lines.append("- " + displayName(check) + detail(of: check, standing: standing, in: pullRequest, readings: readings))
            }
        }
        let paired = Dictionary(grouping: pullRequest.checks, by: \.rollupKey).filter { $0.value.count > 1 }.keys
        for standing in Standing.allCases where ![Standing.failed, .cancelled].contains(standing) {
            let names = standings.filter { $0.standing == standing }.map {
                displayName($0.check, showRun: paired.contains($0.check.rollupKey))
            }
            if !names.isEmpty { lines.append(standing.title + ": " + names.joined(separator: ", ")) }
        }
        if taken == nil, standings.contains(where: { Standing.awaited.contains($0.standing) }) {
            lines.append(waited.map { "Still pending after \($0) s: call ci_status again with wait to keep waiting." }
                ?? "Pass wait (seconds) to be told when they end.")
        }
        return lines.joined(separator: "\n")
    }

    /// The Actions runs of the pull request's repository that failed checks
    /// belong to, once over (as `CIFailure.redChecks`): a run with a job
    /// still going has no log to read.
    static func failedRuns(_ pullRequest: PRInfo) -> [CIFailure.Run] {
        let going = Set(pullRequest.checks.filter { $0.result == .pending }.compactMap(run(of:)))
        let red = [Standing.failed, .cancelled].flatMap { standing in pullRequest.checks.filter { self.standing(of: $0) == standing } }
        return Array(CIFailure.runs(of: red, in: pullRequest).filter { !going.contains($0) }.prefix(maxRuns))
    }

    private static func detail(
        of check: GitHub.Check, standing: Standing, in pullRequest: PRInfo,
        readings: [CIFailure.Run: Result<RunReading, Refusal>]
    ) -> String {
        guard let run = run(of: check), CIFailure.runs(of: [check], in: pullRequest) == [run] else {
            return standing == .failed ? ": not a GitHub Actions run of this repository, so Nirux doesn't read it." : ""
        }
        guard let reading = readings[run] else {
            let going = pullRequest.checks.contains { $0.result == .pending && self.run(of: $0) == run }
            return going ? ": its run \(run.id) is still going; its log is read once the run is over."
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
