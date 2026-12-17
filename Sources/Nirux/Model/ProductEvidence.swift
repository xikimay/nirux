import Foundation

/// A PR rollup has no SHA. Only the commit query supplies the journal's test results.
struct ProductEvidence: Sendable {
    typealias Pull = ProductTask.Evidence.PullRequest
    typealias Tests = [ProductTask.TestRun]
    typealias Check = @Sendable (_ url: String, _ head: String) -> Tests?
    typealias Lookup = @Sendable (String) -> Result<MergeWait.LookedUp?, MergeWait.LookUpFailure>

    var live: [String: PRInfo]
    var past: [String: [AgentSessionRecord.PullRequest]]

    struct News: Sendable {
        var found: [String: MergeWait.LookedUp] = [:]
        var tested: [String: (sha: String, runs: Tests)] = [:]

        func tests(_ url: String, _ head: String?) -> Tests? {
            guard let head, let test = tested[url], test.sha == head else { return nil }
            return test.runs
        }
    }

    static func check(_ url: String, _ head: String) -> Tests? {
        guard let pull = CIFailure.pullRequest(url: url), pull.repository.hasPrefix(GitHub.host + "/"),
              let sha = GitHub.objectID(head) else { return nil }
        let repository = String(pull.repository.dropFirst(GitHub.host.count + 1))
        let call = GitHub.CLI.Call(GitHubCLIQueueClient.checksArguments(repository: repository, sha: sha))
        guard let checks = try? GitHub.CLI.run(call).flatMap(\.result).flatMap({ MergeQueue.parseChecks($0, sha: sha) }).get() else {
            return nil
        }
        return tests(checks)
    }

    /// A separate all-skipped workflow can hide the job that actually checked this commit.
    private static func reportedRuns(_ runs: [MergeQueue.CommitChecks.CheckRun]) -> [MergeQueue.CommitChecks.CheckRun] {
        let latest = MergeQueue.latestRuns(runs)
        let skipped = Set(Dictionary(grouping: runs, by: \.workflowRunID).compactMap { id, jobs in
            jobs.allSatisfy { $0.status == "COMPLETED" && $0.conclusion == "SKIPPED" } ? id : nil
        })
        guard !skipped.isEmpty else { return latest }
        let visible = Set(latest.map(\.id))
        let regular = runs.filter { run in run.workflowRunID.map { !skipped.contains($0) } ?? true }
        return latest + MergeQueue.latestRuns(regular).filter {
            $0.workflowRunID != nil && $0.conclusion != "SKIPPED" && !visible.contains($0.id)
        }
    }

    static func tests(_ checks: MergeQueue.CommitChecks) -> Tests {
        let jobs: Tests = reportedRuns(checks.runs).map { run in
            let result: ProductTask.TestRun.Result = switch run.status == "COMPLETED" ? run.conclusion : nil {
            case "SUCCESS": .passed
            case "SKIPPED": .skipped
            case "NEUTRAL": .neutral
            case "CANCELLED": .cancelled
            case nil: .pending
            case let other: GitHub.isRedCheck(other) ? .failed : .neutral
            }
            return .init(GitHub.qualifiedName(name: run.name, workflow: run.workflow) ?? run.name, result, run: run.workflowRunID)
        }
        let statuses: Tests = checks.statuses.map {
            .init($0.context, $0.state == "SUCCESS" ? .passed : ["ERROR", "FAILURE"].contains($0.state) ? .failed : .pending)
        }
        return (jobs + statuses).sorted { ($0.name, $0.run ?? 0) < ($1.name, $1.run ?? 0) }
    }

    func history(_ item: ProductTask) -> [AgentSessionRecord.PullRequest] {
        item.sessions.flatMap { past[$0.id] ?? [] }
    }

    func archived(_ item: ProductTask) -> Set<String> {
        Set(item.pullRequests.map(\.url) + history(item).map(\.url))
            .subtracting(item.pullRequests.filter { $0.isMerged && $0.head != nil }.map(\.url))
            .subtracting(item.sessions.compactMap { live[$0.id]?.url })
    }

    func read(_ tasks: [ProductTask], lookup: Lookup, check: Check) -> News {
        var news = News()
        var heads: [String: String] = [:]
        for task in tasks {
            let merged = task.pullRequests.filter(\.isMerged)
            for pull in merged where pull.tests.isEmpty || pull.tests.contains(where: \.result.blocksAfterMerge) {
                heads[pull.url] = pull.head
            }
            for info in task.sessions.compactMap({ live[$0.id] }) {
                guard let head = GitHub.objectID(info.headRefOid) else { continue }
                if info.state == .merged && merged.contains(where: { $0.url == info.url && $0.head == head }) { continue }
                heads[info.url] = head
            }
        }
        for url in Set(tasks.flatMap(archived)).sorted() {
            if case .success(let found?) = lookup(url) {
                news.found[url] = found
                heads[url] = found.head
            }
        }
        for (url, head) in heads {
            if let tests = check(url, head) { news.tested[url] = (head, tests) }
        }
        return news
    }

    @MainActor
    func pulls(_ task: ProductTask, changelog: ChangelogStore?, news: News = News()) -> [Pull] {
        func build(_ url: String) -> Int? { changelog?.build(pullRequestAt: url) }
        var sources: [String: Set<String>] = [:]
        if task.canUndoLinks {
            for session in task.sessions {
                if let url = live[session.id]?.url { sources[url, default: []].insert(session.id) }
                for pull in past[session.id] ?? [] { sources[pull.url, default: []].insert(session.id) }
            }
        }
        var result = task.sessions.compactMap { live[$0.id] }.map {
            Pull($0, build: build($0.url), tests: news.tests($0.url, $0.headRefOid))
        }
        for url in archived(task).sorted() {
            if let found = news.found[url], let pull = Pull(found, at: url, build: build(url), tests: news.tests(url, found.head)) {
                result.append(pull)
            }
        }
        for pull in task.pullRequests where pull.isMerged && !result.contains(where: { $0.url == pull.url }) {
            let nightly = build(pull.url)
            let tests = news.tests(pull.url, pull.head)
            guard nightly != nil || tests != nil || sources[pull.url] != nil else { continue }
            result.append(.init(number: pull.number, url: pull.url, state: nightly == nil ? .merged : .carried,
                                mergedAt: pull.mergedAt, head: pull.head, tests: tests, build: nightly))
        }
        for index in result.indices { result[index].sources = sources[result[index].url] ?? [] }
        return result
    }
}

extension ProductTask.Evidence.PullRequest {
    init(_ info: PRInfo, isCarried: Bool = false, build: Int? = nil, tests: [ProductTask.TestRun]? = nil) {
        let state: State = switch info.state {
        case .merged: isCarried || build != nil ? .carried : .merged
        case .closed: .closed
        case .open:
            if info.mergeable == "CONFLICTING" {
                .conflicts
            } else if GitHub.objectID(info.headRefOid) != nil {
                .open
            } else if info.ciStatus == "FAILURE" {
                .checksFailed(info.checks.first { $0.result == .failure }?.name ?? "A check")
            } else if info.ciStatus == "PENDING" {
                .checksRunning
            } else {
                info.mergeStateStatus == "CLEAN" && !info.isDraft ? .readyToMerge : .open
            }
        }
        self.init(number: info.number, url: info.url, state: state, mergedAt: info.mergedAt.map(Date.init(timeIntervalSince1970:)),
                  head: GitHub.objectID(info.headRefOid), tests: tests, build: build)
    }

    /// `url` is the one asked about: a renamed repository answers with another. Nil for a state Nirux doesn't know.
    init?(_ found: MergeWait.LookedUp, at url: String, isCarried: Bool = false, build: Int? = nil, tests: [ProductTask.TestRun]? = nil) {
        guard let standing = found.state else { return nil }
        let state: State = switch standing {
        case .open: .open
        case .closed: .closed
        case .merged: isCarried || build != nil ? .carried : .merged
        }
        self.init(number: found.number, url: url, state: state, mergedAt: found.mergedAt, head: found.head, tests: tests, build: build)
    }
}
