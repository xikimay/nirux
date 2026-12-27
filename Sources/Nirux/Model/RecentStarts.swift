import Foundation

/// When a task started, and for whom.
struct TaskStart: Codable, Equatable {
    let at: TimeInterval
    /// The workspace whose agent started it, or proposed it in the New
    /// sheet. Nil: the user, or an agent Nirux can't name
    /// (`WorkspaceState.startedByAgent`).
    let askedBy: String?
}

/// What start_task's answer adds: the open tasks others just started in the
/// caller's space, so work asked of two agents shows at the second start.
enum RecentStarts {
    /// A working day: the same work is asked for twice in one, and a longer
    /// list would be read at every start.
    static let window: TimeInterval = 8 * 3600
    static let maxListed = 5

    struct Other {
        /// Its line up to who started it, as list_tasks begins it.
        let place: String
        let goal: String?
        let starter: String
        let startedAt: TimeInterval
    }

    /// The newest first; nil when none is recent. `listener`: whom the
    /// caller tells of a double.
    static func note(_ others: [Other], now: TimeInterval, listener: String) -> String? {
        let recent = others.filter { now - $0.startedAt < window }.sorted { $0.startedAt > $1.startedAt }
        guard !recent.isEmpty else { return nil }
        let lines = recent.prefix(maxListed).map { other in
            "\(other.place) · started by \(other.starter), \(SessionHistory.ago(now - other.startedAt))"
                + (other.goal.map { "\n  goal: “\($0)”" } ?? "")
        }
        let more = recent.count > maxListed ? ["(and \(recent.count - maxListed) more)"] : []
        return (["Others started these in this space recently, and they are still open:"] + lines + more
            + ["If one of them is the same work, only one should go on: tell \(listener), and stop the new one if you can."])
            .joined(separator: "\n")
    }
}
