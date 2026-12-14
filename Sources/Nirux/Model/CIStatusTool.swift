import Foundation

/// `ci_status`, for every agent Nirux starts: where a pull request's checks
/// stand and, for a failed GitHub Actions run of its repository, what its log
/// says, read with CITriage's parser. The MCP server answers it with `gh` in
/// the agent's folder: read-only, no model. What GitHub returns is untrusted:
/// it goes back as the tool's text only, its invisible characters shown as
/// code points.
enum CIStatusTool {
    static let name = "ci_status"
    /// Seconds: Claude Code's own cap on a shell command. Codex is given
    /// longer (`NiruxMCPServer.codexToolTimeout`).
    static let maxWait = 600
    static let pollInterval: TimeInterval = 30
    /// How long a wait gives GitHub to show a push: checks that haven't
    /// appeared, or a head that isn't the checkout's yet, may never come.
    static let settleTime: TimeInterval = 60
    /// Failed runs whose log one call reads.
    static let maxRuns = 3
    static let maxLinesPerJob = 12
    static let maxLineLength = 300
    static let maxLength = 8_000

    struct Effects: Sendable {
        var gh: GitHub.CLI.Runner
        /// The checkout's HEAD commit in a folder.
        var head: @Sendable (String) -> String?
        var sleep: @Sendable (TimeInterval) -> Void
        var now: @Sendable () -> TimeInterval

        static let live = Effects(
            gh: GitHub.CLI.installed, head: { GitDetect.head(at: $0, timeout: 10) },
            sleep: { Thread.sleep(forTimeInterval: $0) }, now: { ProcessInfo.processInfo.systemUptime }
        )
    }

    static var definition: [String: Any] {
        [
            "name": name,
            "title": "Read a pull request's CI",
            "description": """
                Where a pull request's checks stand, by their latest run: failed, cancelled (no verdict), running, \
                queued (no runner yet), pending, passed. For a failed GitHub Actions run of the repository, once the \
                whole run is over: the failing tests and errors its log names (file:line message), or why a job ran \
                no step (no runner took it). Your branch's pull request unless you name another of this repository. \
                With wait, it reads GitHub again every \(Int(pollInterval)) s until no check is pending, for at most \
                the seconds given, then says what still is. Use it rather than gh pr checks, gh run view or a sleep loop.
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
                        "description": "Seconds to wait for pending checks, at most \(maxWait). Default 0: read once."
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

        let folder = context.workingDirectory
        let read = { pullRequest(number, in: folder, gh: effects.gh) }
        var pullRequest: PRInfo
        switch read() {
        case .success(let found): pullRequest = found
        case .failure(let refusal): return refused(refusal.text)
        }
        // Your own branch's: GitHub may not have the push yet.
        let head = number == nil ? effects.head(folder) : nil
        let start = effects.now()
        var elapsed: TimeInterval { effects.now() - start }
        while elapsed < TimeInterval(wait), isAwaited(pullRequest, head: head, settling: elapsed < settleTime) {
            effects.sleep(min(pollInterval, TimeInterval(wait) - elapsed))
            // A read that fails while waiting keeps the last one.
            if case .success(let next) = read() { pullRequest = next }
        }
        let text = report(pullRequest, head: head, waited: wait > 0 ? Int(elapsed.rounded()) : nil, gh: effects.gh)
        return .init(text: text.count > maxLength ? String(text.prefix(maxLength)) + "\n… (cut)" : text, isError: false)
    }

    static func pullRequestArguments(_ number: Int?) -> [String] {
        ["pr", "view"] + (number.map { [String($0)] } ?? []) + ["--json", PRDetect.pullRequestFields]
    }

    private static func pullRequest(_ number: Int?, in folder: String, gh: GitHub.CLI.Runner) -> Result<PRInfo, Refusal> {
        switch gh(.init(pullRequestArguments(number), in: URL(fileURLWithPath: folder))).flatMap(\.result) {
        case .success(let data):
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let info = PRDetect.pullRequestInfo(from: json)
            else { return .failure(Refusal(text: visible(GitHub.CLI.Failure.unreadable(output: data).message))) }
            return .success(info)
        case .failure(.ghMissing):
            return .failure(Refusal(text: "\(GitHub.CLI.missing): Nirux can't read the checks."))
        case .failure(let failure):
            return .failure(Refusal(text: "gh: " + visible(failure.message)))
        }
    }

    /// Whether a wait goes on: a check is pending, or, while it settles,
    /// GitHub shows no check or another head than the checkout's.
    static func isAwaited(_ pullRequest: PRInfo, head: String?, settling: Bool) -> Bool {
        guard pullRequest.state == .open else { return false }
        if pullRequest.checks.contains(where: { $0.result == .pending }) { return true }
        return settling && (pullRequest.checks.isEmpty || (head != nil && pullRequest.headRefOid != head))
    }

    // MARK: - Where each check stands

    enum Standing: CaseIterable {
        case failed, cancelled, running, queued, waiting, pending, passed, skipped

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

    static func report(_ pullRequest: PRInfo, head: String?, waited: Int?, gh: GitHub.CLI.Runner) -> String {
        let standings = pullRequest.checks.map { (check: $0, standing: standing(of: $0)) }
        let counts = Standing.allCases.compactMap { standing in
            let count = standings.filter { $0.standing == standing }.count
            return count == 0 ? nil : "\(count) \(standing.word)"
        }
        let draft = pullRequest.isDraft ? ", draft" : ""
        var lines = ["PR #\(pullRequest.number) (\(pullRequest.state.word)\(draft)) at \(short(pullRequest.headRefOid)): "
            + (counts.isEmpty ? "no checks yet." : counts.joined(separator: ", ") + ".")]
        if let head, let pullRequestHead = pullRequest.headRefOid, head != pullRequestHead {
            lines.append("Your checkout's HEAD is \(short(head)), not the pull request's head: push it, or call again once GitHub has it.")
        }
        let runs = failedRuns(pullRequest)
        let readings = Dictionary(uniqueKeysWithValues: runs.map { ($0, read($0, headSHA: pullRequest.headRefOid, gh: gh)) })
        for standing in [Standing.failed, .cancelled] {
            let checks = standings.filter { $0.standing == standing }.map(\.check)
            guard !checks.isEmpty else { continue }
            lines.append(standing.title + ":")
            for check in checks {
                lines.append("- " + displayName(check) + detail(of: check, standing: standing, in: pullRequest, runs: runs, readings: readings))
            }
        }
        for standing in Standing.allCases where ![Standing.failed, .cancelled].contains(standing) {
            let names = standings.filter { $0.standing == standing }.map { displayName($0.check) }
            if !names.isEmpty { lines.append(standing.title + ": " + names.joined(separator: ", ")) }
        }
        if standings.contains(where: { [Standing.running, .queued, .waiting, .pending].contains($0.standing) }) {
            lines.append(waited.map { "Still pending after \($0) s: call ci_status again with wait to keep waiting." }
                ?? "Pass wait (seconds) to wait for them.")
        }
        return lines.joined(separator: "\n")
    }

    /// The Actions runs of the pull request's repository that failed checks
    /// belong to, once over (as `CIFailure.redChecks`): a run with a job
    /// still going has no log to read.
    static func failedRuns(_ pullRequest: PRInfo) -> [CIFailure.Run] {
        let going = Set(pullRequest.checks.filter { $0.result == .pending }.compactMap(run(of:)))
        let failed = pullRequest.checks.filter { [Standing.failed, .cancelled].contains(standing(of: $0)) }
        return Array(CIFailure.runs(of: failed, in: pullRequest).filter { !going.contains($0) }.prefix(maxRuns))
    }

    private static func detail(
        of check: GitHub.Check, standing: Standing, in pullRequest: PRInfo, runs: [CIFailure.Run],
        readings: [CIFailure.Run: Result<RunReading, Refusal>]
    ) -> String {
        guard let run = run(of: check), CIFailure.runs(of: [check], in: pullRequest) == [run] else {
            return standing == .failed ? ": not a GitHub Actions run of this repository, so Nirux doesn't read it." : ""
        }
        guard let reading = readings[run] else {
            let going = pullRequest.checks.contains { $0.result == .pending && self.run(of: $0) == run }
            return going ? ": its run \(run.id) is still going; its log is read once the run is over."
                : ": run \(run.id), not read (\(maxRuns) runs a call)."
        }
        switch reading {
        case .failure(let refusal):
            return ": run \(run.id) couldn't be read: \(refusal.text)"
        case .success(let reading):
            let lines = reading.jobs[check.name] ?? []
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

    private static func read(_ run: CIFailure.Run, headSHA: String?, gh: GitHub.CLI.Runner) -> Result<RunReading, Refusal> {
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
        for job in facts.redJobs where job.stepCount == 0 {
            let annotations = CITriageInvestigation.annotationsArguments(run, job: job)
                .flatMap { try? read($0, timeout: 30, maxBytes: 1 << 20).get() }
                .map { String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init) }
            reading.jobs[job.name] = [annotations.flatMap(CITriage.neverRanReason(annotations:)) ?? "It ran no step."]
        }
        let failed = facts.redJobs.filter { $0.stepCount > 0 && $0.conclusion != "cancelled" }
        guard !failed.isEmpty else { return .success(reading) }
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

    private static func displayName(_ check: GitHub.Check) -> String {
        visible(String((check.qualifiedName ?? check.name).prefix(120)))
    }

    private static func short(_ sha: String?) -> String {
        sha.map { String($0.prefix(7)) } ?? "an unknown commit"
    }

    /// Escapes, line breaks and other invisible characters as code points.
    private static func visible(_ text: String) -> String {
        BranchReview.visible(text)
    }
}
