import Foundation

/// An agent that waits for a pull request's checks with its turn over:
/// ci_status noted it, and Nirux types one line at its prompt when they
/// ended (docs/design/pr-follow-up.md, "An agent that waits for its
/// checks"). Kept in the pull request's entry (`PRFollowUp.Entry.asks`).
struct ChecksAsk: Codable, Equatable, Sendable {
    let workspaceID: String
    let agentUUID: String
    /// Its Claude's conversation: another one never asked.
    let sessionID: String?
    /// The commit whose checks it waits for.
    let head: String
    /// The head GitHub showed then: the one before a push it shows late.
    let shownHead: String?
    let askedAt: TimeInterval

    /// GitHub lists a job that needs others only once they ended, and a
    /// push's workflows after its first statuses.
    static let settle: TimeInterval = 30
    /// For a rerun or a new run to take a cancelled check's place.
    static let cancelledSettle: TimeInterval = 3 * 60
    /// Without a check by then, the repository may run none.
    static let emptyLimit: TimeInterval = 5 * 60

    /// Checks that never end, or that Nirux can't read, leave no agent waiting.
    func isLate(at now: TimeInterval) -> Bool { now - askedAt >= ChecksWatch.pendingLimit }

    /// Checks were cancelled, and nothing calls for a fix: no failure, no conflict.
    static func mayRunAgain(_ pullRequest: PRInfo) -> Bool {
        let standings = Set((pullRequest.checks + pullRequest.hiddenChecks).map(CIStatusTool.standing))
        return standings.contains(.cancelled) && !standings.contains(.failed) && pullRequest.mergeable != "CONFLICTING"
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
            + (standings.isSubset(of: [.passed, .skipped]) ? "" : " ci_status says why.")
    }
}
