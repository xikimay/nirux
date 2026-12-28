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
        standing = CIStatusTool.standing(of: whole)
        let red = jobs.filter { $0.check.result == .failure }
        mayRunAgain = !red.contains { $0.hasRun && CIStatusTool.standing(of: $0.check) == .failed }
            && (standing == .cancelled || (standing == .failed && !red.isEmpty))
    }

    /// Runs gh: off the main thread.
    static func read(_ run: CIFailure.Run, gh: GitHub.CLI.Runner = GitHub.CLI.installed) -> RunRead? {
        (try? gh(.init(arguments(id: run.id, repository: run.repository))).flatMap(\.result).get()).flatMap(RunRead.init(fromRunView:))
    }
}
