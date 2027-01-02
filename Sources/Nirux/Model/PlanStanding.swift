import Foundation

/// Where one agent stands against its plan, as the title bar's ring shows
/// it: the limit that stops it first (`QuotaLimit.binding`; Antigravity's
/// lowest in a model group still open), then its others.
struct PlanStanding: Equatable {
    enum Outlook: Equatable {
        /// Nothing fills before it resets, as far as the readings tell.
        case fine
        /// At its pace the limit fills at this time, before it resets.
        case stops(at: TimeInterval)
        /// The limit is full until it resets.
        case out
    }

    let agent: CodingAgent
    /// Its limits, the one that stops it first leading; none: it runs in
    /// Nirux and hasn't reported one yet.
    let balances: [QuotaBalance]
    let outlook: Outlook
    /// The leading limit's: "5-hour window", "Gemini Models · week".
    let limitName: String?
    let resetsAt: TimeInterval?
    /// Every limit it runs on is freshly read and far from full (for
    /// Antigravity, the windows of its open model groups, one past its
    /// reset counting as refilled): the next task can start there.
    let hasRoom: Bool

    private(set) var claudeReports = true
    /// The leading limit's, for Claude and Codex (see `QuotaLimit.hadRoomAt`).
    private(set) var hadRoomAt: TimeInterval?
    /// Raw Antigravity snapshot so model-group capacity checks never infer from aggregate rings.
    private(set) var agyQuota: AgyQuota?

    static func unread(_ agent: CodingAgent, claudeReports: Bool = true) -> Self {
        Self(agent: agent, balances: [], outlook: .fine, limitName: nil, resetsAt: nil, hasRoom: false, claudeReports: claudeReports)
    }

    var leading: QuotaBalance? { balances.first }
    var isInTrouble: Bool { outlook != .fine }

    /// Claude's, Codex's and Antigravity's, in that order: each one with a
    /// reading, or in `running` (the agents running in Nirux) and waited for.
    static func all(
        limits: [QuotaLimit], agy: AgyQuota?, running: Set<CodingAgent>, now: TimeInterval, calendar: Calendar
    ) -> [PlanStanding] {
        QuotaBalance.providers.compactMap { agent -> PlanStanding? in
            let read = agent == .agy
                ? antigravity(agy, now: now, calendar: calendar)
                : plan(agent, limits.filter { $0.agent.rawValue == agent.rawValue }, now: now, calendar: calendar)
            if let read { return read }
            return running.contains(agent) ? .unread(agent) : nil
        }
    }

    private static func plan(_ agent: CodingAgent, _ limits: [QuotaLimit], now: TimeInterval, calendar: Calendar) -> PlanStanding? {
        guard let binding = QuotaLimit.binding(limits) else { return nil }
        let others = limits.filter { $0.id != binding.id }.sorted { $0.length < $1.length }
        let outlook: Outlook
        switch binding.forecast {
        case .reached: outlook = .out
        case .runsOut(let at): outlook = .stops(at: at)
        case .atReset, .quiet, .unknown: outlook = .fine
        }
        let balances = ([binding] + others).map { QuotaBalance.limit($0, now: now, calendar: calendar) }
        return PlanStanding(
            agent: agent, balances: balances, outlook: outlook, limitName: UsageText.windowName(of: binding),
            resetsAt: binding.latest.resetsAt, hasRoom: outlook == .fine && balances.allSatisfy(\.leavesRoom),
            hadRoomAt: binding.hadRoomAt
        )
    }

    /// A full window closes its model group; the others still run. So the
    /// lowest window of an open group leads, and Antigravity is out once a
    /// group is closed and none is open, until the first of them has all
    /// its full windows reset. A disabled window opens nothing. A window
    /// with no share closes nothing and never leads over one that has:
    /// past its reset it has refilled, unreadable it leaves no room, and
    /// room needs a share that leads. A reading with no share at all is
    /// no reading.
    private static func antigravity(_ reading: AgyQuota?, now: TimeInterval, calendar: Calendar) -> PlanStanding? {
        guard let reading else { return nil }
        let balances = QuotaBalance.antigravity(reading, now: now, calendar: calendar)
        guard balances.contains(where: { $0.remaining != nil }) else { return nil }
        let group = { (index: Int) in reading.buckets[index].group }
        let left = { (index: Int) in balances[index].remaining ?? .infinity }
        let back = { (index: Int) in reading.buckets[index].resetsAt ?? .infinity }
        let full = balances.indices.filter { balances[$0].remaining == 0 }
        let open = balances.indices.filter { index in
            !reading.buckets[index].isDisabled && !full.contains { group($0) == group(index) }
        }
        let reopening = full.filter { index in !full.contains { group($0) == group(index) && back($0) > back(index) } }
        guard let leading = open.min(by: { left($0) < left($1) }) ?? reopening.min(by: { back($0) < back($1) }) else { return nil }
        return PlanStanding(
            agent: .agy, balances: [balances[leading]] + balances.indices.filter { $0 != leading }.map { balances[$0] },
            outlook: open.isEmpty ? .out : .fine,
            limitName: balances[leading].name, resetsAt: reading.buckets[leading].resetsAt,
            hasRoom: !open.isEmpty && balances[leading].leavesRoom && !open.contains { balances[$0].remaining == nil && back($0) > now },
            agyQuota: reading
        )
    }
}

extension PlanStanding {
    /// Whose plan it is: "Claude", "Codex", "Antigravity".
    var name: String { agent == .agy ? agent.productName : agent.rawValue.capitalized }

    /// In the title bar, where room is short.
    var shortName: String { agent == .agy ? agent.rawValue : name }

    /// Beside its ring while in trouble: "stops ≈ 16:40" ("≈ 16:40" where
    /// room is short), "back 18:00".
    func phrase(short: Bool, now: TimeInterval, calendar: Calendar) -> String? {
        switch outlook {
        case .fine:
            return nil
        case .stops(let at):
            return (short ? "" : "stops ") + "≈ " + ClaudeUsageLimits.clockText(at, now: now, calendar: calendar)
        case .out:
            return resetsAt.map { "back " + ClaudeUsageLimits.clockText($0, now: now, calendar: calendar) } ?? "out"
        }
    }

    /// Its line in the tooltip and for VoiceOver: the leading limit in words.
    var line: String {
        guard let leading else { return "\(name): no reading yet." }
        return (agent == .agy ? "\(name) · " : "") + leading.description
    }

    /// Where its reading comes from, said while it has none.
    var source: String {
        switch agent {
        case .claude where !claudeReports: "Claude Code’s status line isn’t reporting to Nirux."
        case .claude: "Read from Claude Code’s status line at each response, on a Pro or Max plan."
        case .codex: "Read from Codex’s latest session files."
        default: "Read from /usage in agy, every \(ClaudeUsageLimits.remainingText(AgyQuotaMonitor.interval))."
        }
    }
}

/// The panel's answer to "can I keep working?": the agent that stops
/// first, or that nothing fills, and who has room meanwhile.
struct PlanVerdict: Equatable {
    let title: String
    let detail: String
    /// The agent the title warns about; none while nothing stops.
    let agent: CodingAgent?
    let advice: String?

    var isWarning: Bool { agent != nil }

    init(_ standings: [PlanStanding], now: TimeInterval, calendar: Calendar) {
        // The one already out, then the one stopping soonest.
        func rank(_ standing: PlanStanding) -> TimeInterval {
            if case .stops(let at) = standing.outlook { return at }
            return 0
        }
        guard let first = standings.filter(\.isInTrouble).min(by: { rank($0) < rank($1) }) else {
            let isFresh = standings.contains { $0.leading.map { !$0.stale && $0.remaining != nil } ?? false }
            title = isFresh ? "You can keep working" : standings.contains { $0.leading != nil } ? "No recent reading" : "No reading yet"
            detail = isFresh ? "No current reading predicts a stop before reset." : "A limit shows once its agent reports it."
            agent = nil
            advice = nil
            return
        }
        let limit = first.limitName ?? "limit"
        let reset = first.resetsAt.map { ClaudeUsageLimits.atClockText($0, now: now, calendar: calendar) }
        if case .stops(let at) = first.outlook {
            let pause = first.resetsAt.map { " for " + ClaudeUsageLimits.remainingText($0 - at) } ?? ""
            title = "\(first.name) may pause\(pause)".asWarning
            let clock = ClaudeUsageLimits.clockText(at, now: now, calendar: calendar)
            detail = "At this pace its \(limit) runs out around \(clock)" + (reset.map { " and resets \($0)." } ?? ".")
        } else {
            title = (reset.map { "\(first.name) is back \($0)" } ?? "\(first.name) is out").asWarning
            detail = "Its \(limit) is full."
        }
        agent = first.agent
        let free = standings.filter(\.hasRoom).map(\.name)
        advice = free.isEmpty ? nil
            : "\(free.joined(separator: " and ")) \(free.count == 1 ? "has" : "have") room for the next task."
    }
}
