import Foundation

extension GitHub {
    /// A check run's or a commit status's outcome, in the order the board
    /// shows the worst of several: a skipped or neutral check doesn't hide
    /// a success. (The merge queue has its own rules: neither is green.)
    enum CheckResult: Int, Comparable, Sendable {
        case skipped
        case neutral
        case success
        case pending
        case failure

        static func < (lhs: CheckResult, rhs: CheckResult) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// One entry of a pull request's `statusCheckRollup`: a check run, or a
    /// commit status (`context`). For display only: the rollup carries no
    /// commit, so the merge queue reads checks by commit instead.
    struct Check: Hashable, Sendable {
        /// The job's name, or a commit status's context.
        let name: String
        /// The check run's workflow. Nil (or empty) for a commit status, or
        /// a check run no workflow made (CodeQL's summary check).
        let workflowName: String?
        let result: CheckResult
        /// ISO 8601. Of two runs of one check, the later one counts.
        let startedAt: String?
        /// The check run's `detailsUrl`, or the commit status's `targetUrl`.
        /// Set by whoever posted the check: untrusted.
        let url: String?
        /// A finished check run's conclusion, uppercased (CANCELLED,
        /// TIMED_OUT…); nil for a commit status.
        var conclusion: String?
        var completedAt: String?
        /// GitHub’s run status or commit status state, before board-level grouping.
        var status: String?

        /// `Workflow / job`, as board.json may name it.
        var qualifiedName: String? { GitHub.qualifiedName(name: name, workflow: workflowName) }

        var rollupKey: String { "\(workflowName ?? "")\u{0}\(name)" }

        func matches(_ required: String) -> Bool {
            name == required || qualifiedName == required
        }
    }

    /// A `CheckRun` or a `StatusContext` of the rollup.
    static func check(from json: [String: Any]) -> Check? {
        guard let name = (json["context"] ?? json["name"]) as? String else { return nil }
        let result = checkResult(from: json)
        let conclusion = (json["conclusion"] as? String)?.uppercased() ?? ""
        let url = ((json["detailsUrl"] ?? json["targetUrl"]) as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Check(
            name: name, workflowName: json["workflowName"] as? String, result: result, startedAt: json["startedAt"] as? String, url: url,
            conclusion: result == .pending || conclusion.isEmpty ? nil : conclusion, completedAt: json["completedAt"] as? String,
            status: (json["state"] ?? json["status"]) as? String
        )
    }

    static func checkResult(from json: [String: Any]) -> CheckResult {
        if json["context"] != nil || json["state"] != nil {
            switch (json["state"] as? String)?.uppercased() {
            case "SUCCESS": return .success
            case "FAILURE", "ERROR": return .failure
            default: return .pending
            }
        }
        let status = (json["status"] as? String)?.uppercased() ?? ""
        guard status.isEmpty || status == "COMPLETED" else { return .pending }
        let conclusion = (json["conclusion"] as? String)?.uppercased() ?? ""
        switch conclusion {
        case "SUCCESS": return .success
        case "NEUTRAL": return .neutral
        case "SKIPPED": return .skipped
        case _ where GitHub.isRedCheck(conclusion): return .failure
        default: return .pending
        }
    }

    /// The latest run of each check (by workflow and name), in first-seen
    /// order. The sidebar's pull request keeps them too.
    static func latest(_ checks: [Check]) -> [Check] {
        var latest: [String: Check] = [:]
        var order: [String] = []
        for check in checks {
            let key = check.rollupKey
            guard let known = latest[key] else {
                latest[key] = check
                order.append(key)
                continue
            }
            if startOrder(check) >= startOrder(known) { latest[key] = check }
        }
        return order.compactMap { latest[$0] }
    }

    /// A run not started yet (a rerun waiting for a runner) has no start,
    /// or gh's zero time: it is the latest.
    private static func startOrder(_ check: Check) -> String {
        GitHub.startTime(check.startedAt) ?? "~"
    }

    /// `Workflow / job`, as board.json may name a check; nil without a workflow.
    static func qualifiedName(name: String, workflow: String?) -> String? {
        guard let workflow, !workflow.isEmpty else { return nil }
        return "\(workflow) / \(name)"
    }
}
