import Foundation

enum PRDetect {
    private struct GitHubCLIContext {
        let executablePath: String
        let repositoryRoot: String
        let timeout: TimeInterval
    }

    enum FetchResult: Sendable {
        case success(context: GitContext, info: PRInfo?)
        case failure
    }

    enum DiffStatsResult: Equatable, Sendable {
        case observed(context: GitContext, stats: String?)
        case notApplicable
        case failure
    }

    /// Inactive workspaces are archival UI. They keep their last-known PR
    /// metadata but must never spend GitHub GraphQL quota in the background.
    static func shouldRefresh(isInactive: Bool, branch: String?) -> Bool {
        guard !isInactive,
              let branch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return false }
        return !branch.isEmpty
    }

    /// Two at a time; one past 10 s gives its place up.
    private static let ghWorkers = BoundedWorkQueue(label: "nirux.pr-detect", width: 2, patience: 10)

    /// Fetch PR info for the given branch. Runs `gh` CLI.
    static func fetchAsync(
        branch: String,
        cwd: String,
        startFolder: String?,
        knownContext: GitContext? = nil,
        completion: @escaping @MainActor @Sendable (FetchResult) -> Void
    ) {
        if let knownContext, knownContext.branch == branch, knownContext.upstreamRepository == nil {
            DispatchQueue.main.async { completion(.failure) }
            return
        }
        ghWorkers.async {
            let result: FetchResult
            if let knownContext, knownContext.branch == branch {
                if let ghPath = GitHub.CLI.installedPath() {
                    result = fetch(branch: branch, ghPath: ghPath, context: knownContext)
                } else {
                    result = .failure
                }
            } else {
                result = fetch(branch: branch, cwd: cwd, startFolder: startFolder)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func fetch(branch: String, cwd: String, startFolder: String?) -> FetchResult {
        guard let ghPath = GitHub.CLI.installedPath(),
              let context = GitDetect.context(at: cwd, startFolder: startFolder),
              context.branch == branch
        else { return .failure }

        return fetch(
            branch: branch,
            ghPath: ghPath,
            context: context
        )
    }

    static func fetch(
        branch: String,
        ghPath: String,
        context: GitContext,
        timeout: TimeInterval = 30, finishedNumber: Int? = nil, includeDirtyHead: Bool = false
    ) -> FetchResult {
        guard let upstreamRepository = context.upstreamRepository else { return .failure }
        let cliContext = GitHubCLIContext(
            executablePath: ghPath,
            repositoryRoot: context.identity.repositoryRoot,
            timeout: timeout
        )
        guard let openCandidates = candidates(
            branch: branch,
            state: "open",
            limit: Int.max,
            cliContext: cliContext
        ) else { return .failure }

        let sortedOpenCandidates = openCandidates
            .filter { GitHub.PullRequestState($0["state"] as? String) == .open }
            .sorted(by: pullRequestNumberDescending)
        if !sortedOpenCandidates.isEmpty {
            if let openCandidate = sortedOpenCandidates.first(where: {
                repository(for: $0) == upstreamRepository
            }) {
                return .success(context: context, info: pullRequestInfo(from: openCandidate))
            }
            guard sortedOpenCandidates.allSatisfy({ repository(for: $0) != nil })
            else { return .failure }
        }

        guard includeDirtyHead || finishedNumber != nil || !context.identity.isDirty else {
            return .success(context: context, info: nil)
        }
        guard let head = context.identity.head else {
            return .success(context: context, info: nil)
        }

        guard let terminalCandidates = candidates(
            branch: branch,
            state: "all",
            limit: Int.max,
            cliContext: cliContext
        ) else { return .failure }
        let matchingTerminalCandidates = terminalCandidates
            .filter {
                guard let state = GitHub.PullRequestState($0["state"] as? String) else { return false }
                guard state == .merged || state == .closed else { return false }
                if let finishedNumber { return $0["number"] as? Int == finishedNumber }
                return ($0["headRefOid"] as? String) == head
            }
        guard matchingTerminalCandidates.allSatisfy({ repository(for: $0) != nil })
        else { return .failure }
        let terminalCandidate = matchingTerminalCandidates
            .filter { repository(for: $0) == upstreamRepository }
            .sorted(by: pullRequestNumberDescending)
            .first
        return .success(
            context: context,
            info: terminalCandidate.flatMap { pullRequestInfo(from: $0) }
        )
    }

    /// What `gh pr list` and `gh pr view` are asked for: what
    /// `pullRequestInfo(from:)` and `repository(for:)` read.
    static let pullRequestFields = [
        "number", "state", "headRefOid", "headRepositoryOwner",
        "headRepository", "isDraft", "statusCheckRollup",
        "reviewDecision", "mergeable", "mergeStateStatus", "url", "additions",
        "deletions", "changedFiles", "baseRefName", "autoMergeRequest", "createdAt", "mergedAt"
    ].joined(separator: ",")

    private static func candidates(
        branch: String,
        state: String,
        limit: Int,
        cliContext: GitHubCLIContext
    ) -> [[String: Any]]? {
        let call = GitHub.CLI.Call(
            ["pr", "list", "--head", branch, "--state", state, "--json", pullRequestFields, "--limit", String(limit)],
            in: URL(fileURLWithPath: cliContext.repositoryRoot), timeout: cliContext.timeout
        )
        let output = try? GitHub.CLI.run(call, gh: cliContext.executablePath).flatMap(\.result).get()
        return output.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
    }

    /// A pull request by its url, as GitHub's JSON (`CIStatusTool.fields`).
    /// Runs gh: off the main thread.
    static func candidate(at url: String, gh: GitHub.CLI.Runner) -> [String: Any]? {
        let output = try? gh(.init(["pr", "view", url, "--json", CIStatusTool.fields])).flatMap(\.result).get()
        return output.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static func pullRequestNumberDescending(
        _ lhs: [String: Any],
        _ rhs: [String: Any]
    ) -> Bool {
        (lhs["number"] as? Int ?? 0) > (rhs["number"] as? Int ?? 0)
    }

    static func pullRequestInfo(
        from candidate: [String: Any], selectingChecks: ([GitHub.Check]) -> [GitHub.Check] = GitHub.latest
    ) -> PRInfo? {
        guard let state = GitHub.PullRequestState(candidate["state"] as? String) else { return nil }
        let rollup = candidate["statusCheckRollup"] as? [[String: Any]] ?? []
        let runs = rollup.compactMap(GitHub.check(from:))
        let checks = selectingChecks(runs)
        let unnamed = rollup.filter { $0["name"] == nil && $0["context"] == nil }
        let ciStatus: String? = switch (checks.map(\.result) + unnamed.map(GitHub.checkResult(from:))).max() {
        case .failure: "FAILURE"
        case .pending: "PENDING"
        case .success, .skipped, .neutral: "SUCCESS"
        case nil: nil
        }

        return PRInfo(
            number: candidate["number"] as? Int ?? 0,
            state: state,
            isDraft: candidate["isDraft"] as? Bool ?? false,
            ciStatus: ciStatus,
            checks: checks,
            hiddenChecks: CIStatusTool.reportedChecks(runs, of: candidate).filter { !checks.contains($0) },
            reviewDecision: candidate["reviewDecision"] as? String,
            mergeable: candidate["mergeable"] as? String,
            mergeStateStatus: candidate["mergeStateStatus"] as? String,
            url: candidate["url"] as? String ?? "",
            additions: candidate["additions"] as? Int,
            deletions: candidate["deletions"] as? Int,
            changedFiles: candidate["changedFiles"] as? Int,
            headRefOid: (candidate["headRefOid"] as? String)?.lowercased(),
            baseRefName: candidate["baseRefName"] as? String,
            autoMerges: candidate["autoMergeRequest"] is [String: Any], createdAt: candidate["createdAt"] as? String,
            mergedAt: (candidate["mergedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0)?.timeIntervalSince1970 }
        )
    }

    static func repository(for candidate: [String: Any]) -> GitHubRepository? {
        guard let owner = candidate["headRepositoryOwner"] as? [String: Any],
              let login = owner["login"] as? String,
              let repository = candidate["headRepository"] as? [String: Any],
              let name = repository["name"] as? String,
              let url = candidate["url"] as? String
        else { return nil }
        return GitHubRepository(repositoryURL: url, owner: login, name: name)
    }

    private struct DiffStatsCoalesceKey: Hashable, Sendable {
        let cwd: String
        let startFolder: String?
        let knownContext: GitContext?
    }

    private static let diffStatsReads = SharedReads<DiffStatsCoalesceKey, DiffStatsResult>(on: GitDetect.workers)

    /// Get diff stats via git
    static func diffStatsAsync(
        cwd: String,
        startFolder: String?,
        knownContext: GitContext? = nil,
        completion: @escaping @MainActor @Sendable (DiffStatsResult) -> Void
    ) {
        diffStatsReads.read(
            DiffStatsCoalesceKey(cwd: cwd, startFolder: startFolder, knownContext: knownContext),
            { diffStats(cwd: cwd, startFolder: startFolder, knownContext: knownContext) },
            completion: completion
        )
    }

    static func diffPathsAsync(cwd: String, completion: @escaping @MainActor @Sendable ([String]) -> Void) {
        GitDetect.runLimited({ diffPaths(cwd: cwd) }, completion: completion)
    }

    static func diffStats(
        cwd: String,
        startFolder: String? = nil,
        knownContext: GitContext? = nil,
        gitPath: String = "/usr/bin/git"
    ) -> DiffStatsResult {
        let context: GitContext
        if let knownContext {
            context = knownContext
        } else {
            switch GitDetect.observe(at: cwd, startFolder: startFolder, gitPath: gitPath) {
            case .observed(let observedContext):
                context = observedContext
            case .notRepository:
                return .notApplicable
            case .failure:
                return .failure
            }
        }
        guard context.identity.hasTrackedDiff else {
            return .observed(context: context, stats: nil)
        }
        guard let output = gitOutput(
            arguments: noIndexRefresh + ["diff", "--shortstat"],
            cwd: cwd,
            gitPath: gitPath
        ) else { return .failure }
        let stats = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return .observed(context: context, stats: stats.isEmpty ? nil : stats)
    }

    private static func diffPaths(cwd: String) -> [String] {
        // User-initiated: unlike the background shortstat, this may refresh
        // the index, or it would list touched-but-unchanged files.
        guard let output = gitOutput(arguments: ["diff", "--name-only"], cwd: cwd) else { return [] }
        return output
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.isEmpty }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// `git diff` refreshes and rewrites `.git/index` even under
    /// GIT_OPTIONAL_LOCKS=0. `--shortstat` still leaves stat-only changes
    /// out without the refresh (`--name-only` would not).
    private static let noIndexRefresh = ["-c", "diff.autoRefreshIndex=false"]

    private static func gitOutput(
        arguments: [String],
        cwd: String,
        gitPath: String = "/usr/bin/git"
    ) -> String? {
        guard let result = BoundedProcess.run(
            executableURL: URL(fileURLWithPath: gitPath),
            arguments: arguments,
            currentDirectoryURL: URL(fileURLWithPath: cwd),
            environment: GitDetect.readOnlyEnvironment
        ), result.terminationStatus == 0 else { return nil }
        return String(data: result.standardOutput, encoding: .utf8) ?? ""
    }
}
