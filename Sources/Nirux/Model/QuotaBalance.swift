import Foundation

/// One plan window. Keep the forecast separate from the reported reset.
struct QuotaBalance: Equatable {
    static let providers: [CodingAgent] = [.claude, .codex, .agy]
    let name: String
    let window: String
    let group: String?
    let resetClock: String?
    let remaining: Double?
    let warning: String?
    let timing: String
    let age: String?
    let isDisabled: Bool

    var stale: Bool { age != nil }
    var detail: String { [warning, timing, age.map { "Last read \($0) ago" }].compactMap { $0 }.joined(separator: " · ") }
    var description: String { "\(name), \(value). \(detail)" }

    var value: String { percentage.map { "\($0) left" } ?? (isDisabled ? "Off" : "Unknown") }

    var percentage: String? {
        guard let remaining, !isDisabled else { return nil }
        if remaining > 0 && remaining < 1 { return "<1%" }
        if remaining > 99 && remaining < 100 { return ">99%" }
        return "\(Int(remaining.rounded()))%"
    }

    var leavesRoom: Bool { !stale && (remaining ?? 0) > Double(100 - ClaudeUsageLimits.nearLimitPercent) }

    private static func age(_ elapsed: TimeInterval, after span: TimeInterval) -> String? {
        elapsed > span ? ClaudeUsageLimits.remainingText(elapsed) : nil
    }

    private static func reset(_ time: TimeInterval, now: TimeInterval, calendar: Calendar) -> String {
        let reset = ClaudeUsageLimits.resetText(time, now: now, calendar: calendar)
        return reset.prefix(1).uppercased() + reset.dropFirst()
    }

    static func limit(_ limit: QuotaLimit, now: TimeInterval, calendar: Calendar) -> Self {
        let warning: String?
        var timing = reset(limit.latest.resetsAt, now: now, calendar: calendar)
        switch limit.forecast {
        case .reached:
            warning = "Exhausted"
        case .runsOut(let at):
            warning = "Stops ≈ " + ClaudeUsageLimits.clockText(at, now: now, calendar: calendar)
        case .atReset(let percent) where percent > Int(limit.latest.usedPercent.rounded()):
            warning = nil
            timing += " · ≈ \(100 - percent)% left at reset"
        case .atReset, .quiet, .unknown:
            warning = nil
        }
        let age = age(now - limit.latest.time, after: QuotaPace.span(forWindowOf: limit.length))
        let window = UsageText.window(minutes: Int(limit.length / 60)) ?? UsageText.windowName(of: limit)
        let clock = ClaudeUsageLimits.clockText(limit.latest.resetsAt, now: now, calendar: calendar)
        return Self(name: UsageText.longName(of: limit), window: window, group: nil, resetClock: clock, remaining: max(0, 100 - limit.latest.usedPercent),
                    warning: warning, timing: timing, age: age, isDisabled: false)
    }

    static func antigravity(_ reading: AgyQuota?, now: TimeInterval, calendar: Calendar) -> [Self] {
        guard let reading, reading.reportedAt <= now, now - reading.reportedAt <= QuotaPace.sessionSpan else { return [] }
        let age = age(now - reading.reportedAt, after: 2 * AgyQuotaMonitor.interval)
        return reading.buckets.map { bucket in
            let window = bucket.window == "weekly" ? "week" : bucket.window
            let remaining = (bucket.resetsAt ?? .infinity) > now ? bucket.fraction.map { $0 * 100 } : nil
            let timing: String
            if bucket.isDisabled {
                timing = "Off in your plan."
            } else if let resetsAt = bucket.resetsAt, resetsAt <= now {
                timing = "Reset since this reading."
            } else if let resetsAt = bucket.resetsAt {
                timing = reset(resetsAt, now: now, calendar: calendar)
            } else {
                timing = remaining == nil ? "Check /usage in agy." : "Reset time unavailable"
            }
            let clock = bucket.resetsAt.flatMap { $0 > now && !bucket.isDisabled ? ClaudeUsageLimits.clockText($0, now: now, calendar: calendar) : nil }
            return Self(name: "\(bucket.group) · \(window)", window: window == "week" ? "7d" : window, group: bucket.group, resetClock: clock,
                        remaining: remaining, warning: remaining == 0 ? "Exhausted" : nil,
                        timing: timing, age: age, isDisabled: bucket.isDisabled)
        }
    }
}
