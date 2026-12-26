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
    /// Without a check by then, the repository may run none.
    static let emptyLimit: TimeInterval = 5 * 60

    /// What to tell it after a read of its pull request started at `readAt`;
    /// nil: nothing yet. A head that moved since is waited for in turn.
    func line(_ pullRequest: PRInfo, readAt: TimeInterval) -> String? {
        let waited = readAt - askedAt
        let summary = CIStatusTool.summary(pullRequest)
        guard waited >= 0 else { return nil }
        guard pullRequest.state == .open else { return "The pull request whose checks you waited for isn't open any more. " + summary }
        let checks = pullRequest.checks + pullRequest.hiddenChecks
        let standings = Set(checks.map(CIStatusTool.standing))
        let isPushed = pullRequest.headRefOid == head || pullRequest.headRefOid != shownHead
        guard isPushed, !standings.isEmpty, standings.isDisjoint(with: CIStatusTool.Standing.awaited) else {
            let limit = isPushed && standings.isEmpty ? Self.emptyLimit : ChecksWatch.pendingLimit
            return waited < limit ? nil : "The checks you waited for still haven't ended. " + summary
        }
        let ends = checks.compactMap { $0.completedAt.flatMap { try? Date($0, strategy: .iso8601).timeIntervalSince1970 } }
        guard readAt - max(askedAt, ends.max() ?? 0) >= Self.settle else { return nil }
        return "The checks you waited for ended. " + summary
            + (standings.isSubset(of: [.passed, .skipped]) ? "" : " ci_status says why.")
    }
}
