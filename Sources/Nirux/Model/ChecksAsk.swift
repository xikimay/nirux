import Foundation

/// An agent that waits for a pull request's checks, or for a GitHub Actions
/// run, with its turn over: ci_status noted it, and Nirux types one line at
/// its prompt when they ended (docs/design/pr-follow-up.md, "An agent that
/// waits for its checks"). Kept by `PRFollowUpStore`, under the pull
/// request's or the run's url.
struct ChecksAsk: Codable, Equatable, Sendable {
    let workspaceID: String
    let agentUUID: String
    /// Its Claude's conversation: another one never asked.
    let sessionID: String?
    /// The commit whose checks it waits for, or the run tests.
    let head: String
    /// The head GitHub showed then: the one before a push it shows late.
    let shownHead: String?
    let askedAt: TimeInterval

    /// GitHub lists a job that needs others only once they ended, and a
    /// push's workflows after its first statuses.
    static let settle: TimeInterval = 30
    /// For a rerun or a new run to take a cancelled check's place.
    static let cancelledSettle: TimeInterval = 3 * 60
    /// Past the 3 hours, a run GitHub doesn't answer about for this long is
    /// given up: a Mac just awake may have no network yet.
    static let unreadLimit: TimeInterval = 10 * 60
    /// Without a check by then, the repository may run none.
    static let emptyLimit: TimeInterval = 5 * 60

    /// What GitHub says of what an agent waits for.
    enum Read: Equatable, Sendable {
        case pullRequest(PRInfo)
        case run(RunRead)

        /// Runs gh: off the main thread.
        init?(at url: String, gh: GitHub.CLI.Runner = GitHub.CLI.installed) {
            if let run = CIFailure.run(checkURL: url) {
                guard let read = RunRead.read(run, gh: gh) else { return nil }
                self = .run(read)
            } else {
                guard CIFailure.pullRequest(url: url) != nil,
                      let info = PRDetect.candidate(at: url, gh: gh).flatMap({ PRDetect.pullRequestInfo(from: $0) }) else { return nil }
                self = .pullRequest(info)
            }
        }
    }

    /// What an agent waits for, as its row and list_tasks name it.
    enum Awaited: Hashable, Comparable, Sendable {
        case checks(pullRequest: Int)
        /// `workflow`: its name on GitHub, for the screen only; empty until read.
        case run(id: Int, workflow: String)

        var rowText: String {
            switch self {
            case .checks(let number): "Waits for its checks · #\(number)"
            case .run(let id, let workflow): "Waits for " + (workflow.isEmpty ? "run \(id)" : workflow)
            }
        }

        var leadText: String {
            switch self {
            case .checks(let number): "waits for the checks of #\(number) (Nirux tells it when they end)"
            case .run(let id, _): "waits for run \(id) (Nirux tells it when it ends)"
            }
        }
    }

    /// Checks that never end, or that Nirux can't read, leave no agent waiting.
    func isLate(at now: TimeInterval) -> Bool { now - askedAt >= ChecksWatch.pendingLimit }

    /// Checks were cancelled, and nothing calls for a fix: no failure, no conflict.
    static func mayRunAgain(_ pullRequest: PRInfo) -> Bool {
        let standings = Set((pullRequest.checks + pullRequest.hiddenChecks).map(CIStatusTool.standing))
        return standings.contains(.cancelled) && !standings.contains(.failed) && pullRequest.mergeable != "CONFLICTING"
    }

    func line(_ read: Read, readAt: TimeInterval) -> String? {
        switch read {
        case .pullRequest(let pullRequest): line(pullRequest, readAt: readAt)
        case .run(let run): line(run, readAt: readAt)
        }
    }

    /// What a read of its pull request started at `readAt` has to tell it;
    /// nil: nothing yet. A head that moved since is waited for in turn.
    func line(_ pullRequest: PRInfo, readAt: TimeInterval) -> String? {
        guard readAt >= askedAt else { return nil }
        let summary = CIStatusTool.summary(pullRequest)
        guard pullRequest.state == .open else { return "The pull request whose checks you waited for isn't open any more. " + summary }
        guard pullRequest.headRefOid == head || pullRequest.headRefOid != shownHead else { return nil }
        let checks = pullRequest.checks + pullRequest.hiddenChecks
        guard !checks.isEmpty else {
            // A later push's may still come.
            return pullRequest.headRefOid == head && readAt - askedAt >= Self.emptyLimit ? "No check started. " + summary : nil
        }
        let standings = Set(checks.map(CIStatusTool.standing))
        let ends = checks.compactMap { ($0.completedAt ?? $0.startedAt).flatMap { try? Date($0, strategy: .iso8601).timeIntervalSince1970 } }
        let settle = Self.mayRunAgain(pullRequest) ? Self.cancelledSettle : Self.settle
        guard standings.isDisjoint(with: CIStatusTool.Standing.awaited), readAt - max(askedAt, ends.max() ?? 0) >= settle else { return nil }
        return "The checks you waited for ended. " + summary
            + (standings.isSubset(of: [.passed, .skipped]) ? "" : " ci_status with pull_request \(pullRequest.url) says why.")
    }

    /// As for a pull request, of the run it waits for: a new attempt is
    /// waited for in turn. Nothing GitHub names is said: a fork's pull
    /// request chooses its workflows' and tests' names.
    func line(_ read: RunRead, readAt: TimeInterval) -> String? {
        guard readAt >= askedAt, read.isOver(at: readAt, askedAt: askedAt) else { return nil }
        let summary = CIStatusTool.summary(read)
        return switch read.standing {
        case .waiting: "The run you waited for needs an approval. \(summary) Once it has one, call ci_status with run \(read.run.url) and wait."
        case .passed, .skipped: "The run you waited for ended. \(summary)"
        default: "The run you waited for ended. \(summary) ci_status with run \(read.run.url) says why."
        }
    }
}
