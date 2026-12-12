import Foundation

/// One plan window. Keep the forecast separate from the reported reset.
struct QuotaBalance: Equatable {
    static let providers: [CodingAgent] = [.claude, .codex, .agy]
    let name: String
    let remaining: Double?
    let warning: String?
    let timing: String
    let age: String?
    let isDisabled: Bool

    var stale: Bool { age != nil }
    var detail: String { [warning, timing, age].compactMap { $0 }.joined(separator: " · ") }
    var description: String { "\(name), \(value). \(detail)" }

    var value: String {
        if isDisabled { return "Off" }
        guard let remaining else { return "Unknown" }
        if remaining > 0 && remaining < 1 { return "<1% left" }
        if remaining > 99 && remaining < 100 { return ">99% left" }
        return "\(Int(remaining.rounded()))% left"
    }

    var leavesRoom: Bool { !stale && (remaining ?? 0) > Double(100 - ClaudeUsageLimits.nearLimitPercent) }

    private static func age(_ elapsed: TimeInterval, after span: TimeInterval) -> String? {
        elapsed > span ? "Last read \(ClaudeUsageLimits.remainingText(elapsed)) ago" : nil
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
        return Self(name: UsageText.longName(of: limit), remaining: max(0, 100 - limit.latest.usedPercent),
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
            return Self(name: "\(bucket.group) · \(window)", remaining: remaining, warning: remaining == 0 ? "Exhausted" : nil,
                        timing: timing, age: age, isDisabled: bucket.isDisabled)
        }
    }
}
