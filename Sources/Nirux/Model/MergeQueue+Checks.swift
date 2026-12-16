import Foundation

// MARK: - Checks (section 3.2)

extension MergeQueue {
    /// The checks of one head, judged by section 3.2's rules.
    struct ChecksVerdict: Equatable, Sendable {
        /// Required check runs that concluded red.
        var failed: [CommitChecks.CheckRun] = []
        /// Required commit statuses in ERROR or FAILURE.
        var failedStatuses: [String] = []
        /// Required checks that completed neither green nor red: "test (skipped)".
        var notGreen: [String] = []
        /// What to wait for: required names still running or with no check
        /// run yet, and failed runs a rerun replaces until their new run shows.
        var pending: [String] = []
        /// Checks that aren't required and are red.
        var otherFailures: [String] = []

        var allRequiredGreen: Bool {
            failed.isEmpty && failedStatuses.isEmpty && notGreen.isEmpty && pending.isEmpty
        }
    }

    /// Only the latest run of each check counts (the highest id, per
    /// workflow, or app, and name): a rerun replaces the run it reran.
    static func latestRuns(_ runs: [CommitChecks.CheckRun]) -> [CommitChecks.CheckRun] {
        var latest: [String: CommitChecks.CheckRun] = [:]
        var order: [String] = []
        for run in runs {
            let owner = run.workflowID.map { "workflow \($0)" } ?? run.workflow.map { "workflow \($0)" } ?? "app \(run.app ?? "")"
            let key = "\(owner)\u{0}\(run.name)"
            guard let known = latest[key] else {
                latest[key] = run
                order.append(key)
                continue
            }
            if run.id > known.id { latest[key] = run }
        }
        return order.compactMap { latest[$0] }
    }

    /// `name`, or `Workflow / name` as board.json may spell it.
    static func matches(_ run: CommitChecks.CheckRun, required: String) -> Bool {
        run.name == required || GitHub.qualifiedName(name: run.name, workflow: run.workflow) == required
    }

    /// The label a pull request's CI reads to run in full a required check
    /// it otherwise runs as "<name> (selected)".
    static let fullRunLabel = "full-test"

    /// The names a head's checks are read by: a required one that ran
    /// there only as "<name> (selected)", by that run.
    static func selectedStandIns(_ required: [String], ran: (String) -> Bool) -> [String] {
        required.map { name in !ran(name) && ran(name + " (selected)") ? name + " (selected)" : name }
    }

    static func selectedStandIns(_ required: [String], in checks: CommitChecks) -> [String] {
        let latest = latestRuns(checks.runs)
        return selectedStandIns(required) { name in latest.contains { matches($0, required: name) } }
    }

    /// A required check ran on this head only as "<name> (selected)".
    static func ranSelectedOnly(_ checks: CommitChecks, required: [String]) -> Bool {
        selectedStandIns(required, in: checks) != required
    }

    /// Each required name must have a check run, and every run matching it
    /// must be green: several workflows' jobs may share a name. A commit
    /// status of that name can make it red or pending, never green alone.
    /// `replaced` holds the ids of failed runs a rerun replaces: until the
    /// new run shows, they are pending, required or not.
    static func judge(_ checks: CommitChecks, required: [String], replaced: Set<Int> = []) -> ChecksVerdict {
        let latest = latestRuns(checks.runs)
        var verdict = ChecksVerdict()
        for name in required {
            let runs = latest.filter { matches($0, required: name) }
            let statuses = checks.statuses.filter { $0.context == name }
            var failed: [CommitChecks.CheckRun] = []
            var failedStatus = false
            var pending = false
            var queued = false
            var notGreen: String?
            for run in runs {
                let conclusion = run.conclusion?.uppercased() ?? ""
                if replaced.contains(run.id) || run.status.uppercased() != "COMPLETED" {
                    pending = true
                    if ["QUEUED", "WAITING", "PENDING", "REQUESTED"].contains(run.status.uppercased()) { queued = true }
                } else if conclusion == "SUCCESS" {
                    continue
                } else if GitHub.isRedCheck(conclusion) {
                    failed.append(run)
                } else {
                    notGreen = conclusion.isEmpty ? "no conclusion" : conclusion.lowercased()
                }
            }
            for status in statuses {
                switch status.state.uppercased() {
                case "SUCCESS": continue
                case "FAILURE", "ERROR": failedStatus = true
                default: pending = true
                }
            }
            if !failed.isEmpty || failedStatus {
                verdict.failed += failed
                if failedStatus { verdict.failedStatuses.append(name) }
            } else if runs.isEmpty {
                verdict.pending.append("\(name) (not started)")
            } else if pending {
                verdict.pending.append(queued ? "\(name) (queued)" : name)
            } else if let notGreen {
                verdict.notGreen.append("\(name) (\(notGreen))")
            }
        }
        for run in latest where !required.contains(where: { matches(run, required: $0) }) {
            let name = GitHub.qualifiedName(name: run.name, workflow: run.workflow) ?? run.name
            if replaced.contains(run.id) {
                verdict.pending.append("\(name) (rerun not started)")
            } else if run.status.uppercased() == "COMPLETED", GitHub.isRedCheck(run.conclusion),
                      // Only cancelled (a newer run replaced it, no runner came): no verdict on the code.
                      run.conclusion?.uppercased() != "CANCELLED" {
                verdict.otherFailures.append(name)
            }
        }
        for status in checks.statuses where !required.contains(status.context)
            && ["FAILURE", "ERROR"].contains(status.state.uppercased()) {
            verdict.otherFailures.append(status.context)
        }
        return verdict
    }

    /// The required check runs queued or in progress, when they alone keep these checks from green. None otherwise: a
    /// required name without a run, another of its runs neutral, skipped, red or waiting for an approval, its commit
    /// status not green, a run whose rerun hasn't shown, or a red check that isn't required.
    static func onlyUnfinished(_ checks: CommitChecks, required: [String], replaced: Set<Int>) -> [CommitChecks.CheckRun] {
        let latest = latestRuns(checks.runs)
        let statuses = checks.statuses.filter { required.contains($0.context) }
        guard !latest.contains(where: { replaced.contains($0.id) }),
              statuses.allSatisfy({ $0.state.uppercased() == "SUCCESS" }),
              judge(checks, required: required).otherFailures.isEmpty
        else { return [] }
        var unfinished: [CommitChecks.CheckRun] = []
        for name in required {
            let runs = latest.filter { matches($0, required: name) }
            let going = runs.filter { ["REQUESTED", "PENDING", "QUEUED", "IN_PROGRESS"].contains($0.status.uppercased()) }
            let green = runs.filter { $0.status.uppercased() == "COMPLETED" && $0.conclusion?.uppercased() == "SUCCESS" }
            guard !runs.isEmpty, going.count + green.count == runs.count else { return [] }
            unfinished += going
        }
        return unfinished
    }

    /// What the checks were at a merge, for the journal: "test ✓ (run
    /// 900); still running, not required: CodeQL / Analyze (swift)".
    static func checksSummary(_ checks: CommitChecks, required: [String]) -> String {
        let latest = latestRuns(checks.runs)
        let name = { (run: CommitChecks.CheckRun) in GitHub.qualifiedName(name: run.name, workflow: run.workflow) ?? run.name }
        var parts = required.map { requiredName in
            let runs = latest.filter { matches($0, required: requiredName) }.map { run in
                "\(requiredName) ✓" + (run.workflowRunID.map { " (run \($0))" } ?? "")
            }
            let statuses = checks.statuses.filter { $0.context == requiredName }.map { "\($0.context) ✓" }
            return (runs + statuses).joined(separator: ", ")
        }
        let running = latest.filter { run in
            run.status.uppercased() != "COMPLETED" && !required.contains { matches(run, required: $0) }
        }.map(name)
        if !running.isEmpty { parts.append("still running, not required: " + running.joined(separator: ", ")) }
        return parts.joined(separator: "; ")
    }

    /// The runs a rerun of `runID` replaces: every failed job of that
    /// workflow run, required or not, and the required ones it skipped or
    /// otherwise didn't pass, such as a job that needs the failed one.
    static func runsReplaced(byRerunOf runID: Int, in checks: CommitChecks, required: [String]) -> Set<Int> {
        Set(latestRuns(checks.runs).filter { run in
            let conclusion = run.conclusion?.uppercased() ?? ""
            guard run.workflowRunID == runID, run.status.uppercased() == "COMPLETED", conclusion != "SUCCESS" else {
                return false
            }
            return GitHub.isRedCheck(conclusion) || required.contains { matches(run, required: $0) }
        }.map(\.id))
    }
}
