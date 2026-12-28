import Foundation

/// A GitHub Actions run as one read shows it: its latest attempt.
struct RunRead: Equatable, Sendable {
    let run: CIFailure.Run
    let facts: GitHub.WorkflowRun
    /// Its jobs, as a pull request shows its checks.
    let jobs: [GitHub.Check]
    /// Where the run itself stands: a job allowed to fail fails no run.
    let standing: CIStatusTool.Standing
    /// Cancelled or failed, and no job failed once it had started (no runner
    /// took it): a rerun, which keeps the run's id, often follows.
    let mayRunAgain: Bool

    /// Whether an agent that waits since `askedAt` can be told by `time`:
    /// one that may run again is given 3 minutes to.
    func isOver(at time: TimeInterval, askedAt: TimeInterval) -> Bool {
        let end = facts.updatedAt?.timeIntervalSince1970 ?? 0
        return !CIStatusTool.Standing.awaited.contains(standing)
            && (!mayRunAgain || time - max(askedAt, end) >= ChecksAsk.cancelledSettle)
    }

    static func arguments(id: Int, repository: String?) -> [String] {
        ["run", "view", "\(id)"] + (repository.map { ["--repo", $0] } ?? []) + ["--json", GitHub.WorkflowRun.fields + ",jobs"]
    }

    init?(fromRunView data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let facts = GitHub.workflowRun(from: object), let run = facts.url.flatMap(CIFailure.run(checkURL:)), run.id == facts.id,
              let listed = object["jobs"] as? [[String: Any]]
        else { return nil }
        let workflow = facts.workflowName ?? ""
        func check(_ json: [String: Any], url: Any?) -> GitHub.Check? {
            GitHub.check(from: json.merging(["workflowName": workflow, "detailsUrl": url ?? ""]) { $1 })
        }
        guard let whole = check(["name": workflow, "status": facts.status, "conclusion": facts.conclusion ?? ""], url: facts.url) else { return nil }
        let jobs = listed.compactMap { json in
            check(json, url: json["url"]).map { (check: $0, hasRun: (json["steps"] as? [Any])?.isEmpty == false) }
        }
        (self.run, self.facts, self.jobs) = (run, facts, jobs.map(\.check))
        // A first contribution's run, as GitHub holds it.
        let shown = whole.conclusion == "ACTION_REQUIRED" ? .waiting : CIStatusTool.standing(of: whole)
        // One job may wait for an approval while others go on.
        let going = jobs.lazy.map { CIStatusTool.standing(of: $0.check) }.first(where: CIStatusTool.Standing.awaited.contains)
        standing = shown == .waiting ? going ?? .waiting : shown
        let red = jobs.filter { $0.check.result == .failure }
        mayRunAgain = !red.contains { $0.hasRun && CIStatusTool.standing(of: $0.check) == .failed }
            && (standing == .cancelled || (standing == .failed && !red.isEmpty))
    }

    /// Runs gh: off the main thread.
    static func read(_ run: CIFailure.Run, gh: GitHub.CLI.Runner = GitHub.CLI.installed) -> RunRead? {
        (try? gh(.init(arguments(id: run.id, repository: run.repository))).flatMap(\.result).get()).flatMap(RunRead.init(fromRunView:))
    }
}
