import Foundation

/// An agent that waits for a pull request's checks with its turn over:
/// ci_status noted it (`CIStatusTool.ask`), and Nirux tells it at its prompt
/// how the checks of `head` ended (docs/design/pr-follow-up.md, "An agent
/// that waits for its checks"). Kept in the pull request's entry
/// (`PRFollowUp.Entry.asks`).
struct ChecksAsk: Codable, Equatable, Sendable {
    let workspaceID: String
    let agentUUID: String
    let head: String
    let askedAt: TimeInterval

    enum Step: Equatable {
        case wait
        /// The pull request moved on to another head, or a day passed.
        case drop
        case tell(String)
    }

    /// GitHub lists a job that needs others only once they ended: checks
    /// that all just ended may not be all of them.
    static let settle: TimeInterval = 30
    /// Without a check by then, the repository may run none.
    static let emptyLimit: TimeInterval = 5 * 60
    static let lifetime = MissionEventCLI.instructionLifetime

    /// What a read of its pull request started at `readAt` says to do.
    func step(_ pullRequest: PRInfo, readAt: TimeInterval) -> Step {
        let waited = readAt - askedAt
        guard waited >= 0 else { return .wait }
        guard waited < Self.lifetime else { return .drop }
        // GitHub shows a push late.
        guard pullRequest.headRefOid == head else { return waited < CIStatusTool.settleTime ? .wait : .drop }
        let standings = Set(pullRequest.checks.map(CIStatusTool.standing))
        guard !standings.isEmpty, standings.isDisjoint(with: CIStatusTool.Standing.awaited) else {
            guard waited >= (standings.isEmpty ? Self.emptyLimit : ChecksWatch.pendingLimit) else { return .wait }
            return .tell("The checks you waited for still haven't ended. " + CIStatusTool.summary(pullRequest))
        }
        let lastEnd = pullRequest.checks.compactMap { $0.completedAt.flatMap { try? Date($0, strategy: .iso8601) } }.max()
        if let lastEnd, readAt - lastEnd.timeIntervalSince1970 < Self.settle { return .wait }
        return .tell("The checks you waited for ended. " + CIStatusTool.summary(pullRequest)
            + (standings.isSubset(of: [.passed, .skipped]) ? "" : " ci_status says why."))
    }
}
