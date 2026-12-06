import Foundation

/// What Nirux shows of the ledger: the last 24 hours and 7 days by source,
/// task and space, the week day by day, each task's latest context, and the
/// Codex limits: the latest, and each window's readings over the week.
public struct UsageReport: Equatable, Sendable {
    /// Who spent.
    public enum Source: String, CaseIterable, Sendable {
        /// A Claude session's own thread, then its subagents.
        case claude, subagents, codex, agy
        /// Nirux's own one-shot runs.
        case nirux

        init(_ session: UsageSession, _ event: UsageEvent) {
            switch session.key.agent {
            case .claude: self = event.subagentID == nil ? .claude : .subagents
            case .codex: self = .codex
            case .agy: self = .agy
            case .nirux: self = .nirux
            }
        }
    }

    public struct Period: Equatable, Sendable {
        public var since: TimeInterval
        public var total: UsageSummary
        public var sources: [Source: UsageSummary]
        public var tasks: [String: UsageSummary]
        public var spaces: [String: UsageSummary]

        init(since: TimeInterval, total: UsageSummary, sources: [Source: UsageSummary], tasks: [String: UsageSummary], spaces: [String: UsageSummary]) {
            self.since = since
            self.total = total
            self.sources = sources
            self.tasks = tasks
            self.spaces = spaces
        }

        init(_ sessions: [UsageSession], since: TimeInterval) {
            self.since = since
            total = sessions.summary(since: since)
            sources = sessions.summaries(since: since, by: Source.init)
            tasks = sessions.summaries(since: since) { session, _ in session.attribution.taskID }
            spaces = sessions.summaries(since: since) { session, _ in session.attribution.spaceID }
        }
    }

    public struct Day: Equatable, Sendable {
        public var start: TimeInterval
        /// Weighted tokens.
        public var sources: [Source: Double]
    }

    /// A task's latest agent session, the one its row speaks of.
    public struct LatestSession: Equatable, Sendable {
        public var key: UsageSessionKey
        /// Of its own thread, not its subagents'.
        public var contextTokens: Int?
        public var contextWindow: Int?
        public var lastResponseAt: TimeInterval
        /// The subagents it started.
        public var subagents = 0
    }

    public static let dayCount = 7

    public var generatedAt: TimeInterval
    public var day: Period
    /// Today and the 6 days before, from midnight.
    public var week: Period
    /// Oldest first.
    public var days: [Day]
    /// By task ID.
    public var latestSessions: [String: LatestSession]
    public var codexLimits: CodexRateLimits?
    /// By window length in minutes, oldest first.
    public var codexReadings: [Int: [QuotaReading]]
    /// Claude's weighted tokens (its sessions and their subagents) over the
    /// last day, by minute since 1970: what calibrates its plan's percentages
    /// (`QuotaCalibration`).
    public var claudeMinutes: [Int: Double]
    /// Claude's weighted tokens over the last `burnSpan`, by task ID; "" for
    /// sessions outside tasks.
    public var claudeBurn: [String: Double]
    /// Claude's weighted tokens day by day (as `days`), by task ID; "" for
    /// sessions outside tasks: how each day's rise of its weekly limit splits.
    public var claudeDayTasks: [[String: Double]]

    public static let burnSpan: TimeInterval = 30 * 60

    /// The earliest response a report counts at `now`: refresh the ledger
    /// since then.
    public static func since(now: TimeInterval, calendar: Calendar = .current) -> TimeInterval {
        dayStarts(now: now, calendar: calendar)[0]
    }

    public init(sessions: [UsageSession], now: TimeInterval, calendar: Calendar = .current) {
        generatedAt = now
        let starts = Self.dayStarts(now: now, calendar: calendar)
        let weekSince = starts[0]
        let daySince = now - 86_400
        let burnSince = now - Self.burnSpan
        let minSince = min(weekSince, daySince)

        var dayTotal = UsageSummary()
        var daySources: [Source: UsageSummary] = [:]
        var dayTasks: [String: UsageSummary] = [:]
        var daySpaces: [String: UsageSummary] = [:]

        var weekTotal = UsageSummary()
        var weekSources: [Source: UsageSummary] = [:]
        var weekTasks: [String: UsageSummary] = [:]
        var weekSpaces: [String: UsageSummary] = [:]

        var daySourceTotals = Array(repeating: [Source: Double](), count: starts.count)
        var latest: [String: LatestSession] = [:]
        var bestCodexLimit: CodexRateLimits?
        var recentCodexReadings: [CodexRateLimits] = []
        var minutes: [Int: Double] = [:]
        var burn: [String: Double] = [:]
        var dayTasksClaude = Array(repeating: [String: Double](), count: starts.count)
        var priceCache: [String: (input: Double, output: Double, cacheRead: Double)] = [:]

        for session in sessions {
            if let limit = session.rateLimits, bestCodexLimit.map({ limit.reportedAt > $0.reportedAt }) ?? true {
                bestCodexLimit = limit
            }
            for reading in session.rateLimitReadings where reading.reportedAt >= weekSince {
                recentCodexReadings.append(reading)
            }

            let agent = session.key.agent
            let isClaude = agent == .claude
            let isInputRewrite = agent == .codex || agent == .agy
            let taskID = session.attribution.taskID
            let spaceID = session.attribution.spaceID
            let claudeTaskKey = taskID ?? ""
            var mainStream: (lastUse: TimeInterval, cacheLifetime: TimeInterval)?
            var subStreams: [String: (lastUse: TimeInterval?, cacheLifetime: TimeInterval, key: String)] = [:]
            var lastMainTimestamp = -Double.infinity
            var hasMainEvent = false

            for event in session.events {
                let ts = event.timestamp
                let afterCacheExpiry: Bool
                let subKey: String?
                if let subID = event.subagentID {
                    let stream = subStreams[subID]
                    afterCacheExpiry = stream?.lastUse.map { ts - $0 >= stream!.cacheLifetime } ?? false
                    let cachedKey = stream?.key ?? (session.key.id + "/" + subID)
                    subKey = cachedKey
                    if ts > 0 {
                        let lifetime = event.counts.cacheWrite == 0 ? stream?.cacheLifetime
                            : event.counts.hourCacheWrite > 0 ? UsageSummary.hourCacheLifetime : UsageSummary.cacheLifetime
                        subStreams[subID] = (ts, lifetime ?? UsageSummary.cacheLifetime, cachedKey)
                    } else if stream == nil {
                        subStreams[subID] = (nil, UsageSummary.cacheLifetime, cachedKey)
                    }
                } else {
                    hasMainEvent = true
                    if ts > lastMainTimestamp { lastMainTimestamp = ts }
                    afterCacheExpiry = mainStream.map { ts - $0.lastUse >= $0.cacheLifetime } ?? false
                    subKey = nil
                    if ts > 0 {
                        let lifetime = event.counts.cacheWrite == 0 ? mainStream?.cacheLifetime
                            : event.counts.hourCacheWrite > 0 ? UsageSummary.hourCacheLifetime : UsageSummary.cacheLifetime
                        mainStream = (ts, lifetime ?? UsageSummary.cacheLifetime)
                    }
                }

                guard ts >= minSince else { continue }
                let price: (input: Double, output: Double, cacheRead: Double)
                if let model = event.model {
                    if let cached = priceCache[model] {
                        price = cached
                    } else {
                        let computed = TokenCounts.price(model)
                        priceCache[model] = computed
                        price = computed
                    }
                } else {
                    price = (1, 5, 0.05)
                }
                let weighted = event.counts.weighted(price: price)
                let coldWeighted: Double?
                if afterCacheExpiry {
                    let rewrite = isInputRewrite
                        ? TokenCounts(input: event.counts.input)
                        : TokenCounts(cacheWrite: event.counts.cacheWrite, hourCacheWrite: event.counts.hourCacheWrite)
                    coldWeighted = rewrite.context >= UsageSummary.coldRewriteTokens ? rewrite.weighted(price: price) : nil
                } else {
                    coldWeighted = nil
                }
                let source = Source(session, event)

                if ts >= daySince {
                    dayTotal.addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    daySources[source, default: UsageSummary()].addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    if let taskID {
                        dayTasks[taskID, default: UsageSummary()].addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    }
                    if let spaceID {
                        daySpaces[spaceID, default: UsageSummary()].addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    }
                    if isClaude && ts <= now {
                        minutes[Int(ts / 60), default: 0] += weighted
                        if ts >= burnSince { burn[claudeTaskKey, default: 0] += weighted }
                    }
                }

                if ts >= weekSince {
                    weekTotal.addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    weekSources[source, default: UsageSummary()].addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    if let taskID {
                        weekTasks[taskID, default: UsageSummary()].addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    }
                    if let spaceID {
                        weekSpaces[spaceID, default: UsageSummary()].addPrecomputed(event, of: session.key, weighted: weighted, coldRewriteWeighted: coldWeighted, subagentKey: subKey)
                    }
                    var dayIdx = starts.count - 1
                    while dayIdx >= 0 && starts[dayIdx] > ts { dayIdx -= 1 }
                    if dayIdx >= 0 {
                        daySourceTotals[dayIdx][source, default: 0] += weighted
                        if isClaude {
                            dayTasksClaude[dayIdx][claudeTaskKey, default: 0] += weighted
                        }
                    }
                }
            }

            if let taskID, hasMainEvent, lastMainTimestamp > latest[taskID]?.lastResponseAt ?? -.infinity {
                latest[taskID] = LatestSession(
                    key: session.key, contextTokens: session.contextTokens, contextWindow: session.contextWindow,
                    lastResponseAt: lastMainTimestamp, subagents: session.subagents
                )
            }
        }

        day = Period(since: daySince, total: dayTotal, sources: daySources, tasks: dayTasks, spaces: daySpaces)
        week = Period(since: weekSince, total: weekTotal, sources: weekSources, tasks: weekTasks, spaces: weekSpaces)
        days = starts.indices.map { Day(start: starts[$0], sources: daySourceTotals[$0]) }
        latestSessions = latest
        codexLimits = bestCodexLimit
        codexReadings = CodexRateLimits.quotaReadings(recentCodexReadings)
        claudeMinutes = minutes
        claudeBurn = burn
        claudeDayTasks = dayTasksClaude
    }

    private static func dayStarts(now: TimeInterval, calendar: Calendar) -> [TimeInterval] {
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: now))
        return (0..<dayCount).reversed().map { back in
            (calendar.date(byAdding: .day, value: -back, to: today) ?? today).timeIntervalSince1970
        }
    }
}
