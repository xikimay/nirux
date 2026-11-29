import Foundation

/// One displayed plan window. Antigravity's windows belong to model groups.
struct QuotaBalance: Equatable {
    static let providers: [CodingAgent] = [.claude, .codex, .agy]
    let provider: CodingAgent
    let name: String
    let window: String
    let remaining: Double?
    let detail: String
    let tone: UsageText.QuotaTitle.Tone
    let stale: Bool

    var value: String {
        guard let remaining else { return "Unknown" }
        if remaining > 0 && remaining < 1 { return "<1% left" }
        if remaining > 99 && remaining < 100 { return ">99% left" }
        return "\(Int(remaining.rounded()))% left"
    }

    var description: String { "\(name), \(value). \(detail)" }

    static func limit(_ limit: QuotaLimit, now: TimeInterval, calendar: Calendar) -> Self {
        let detail = UsageText.detail(limit, now: now, calendar: calendar)
        let stale = now - limit.latest.time > QuotaPace.span(forWindowOf: limit.length)
        let age = stale ? " · Last read \(ClaudeUsageLimits.remainingText(now - limit.latest.time)) ago" : ""
        let near = limit.latest.usedPercent >= Double(ClaudeUsageLimits.nearLimitPercent)
        return Self(provider: limit.agent == .claude ? .claude : .codex, name: UsageText.longName(of: limit),
                    window: UsageText.window(minutes: Int(limit.length / 60)) ?? "",
                    remaining: max(0, 100 - limit.latest.usedPercent), detail: detail.text + age,
                    tone: detail.tone == .normal && near ? .warning : detail.tone, stale: stale)
    }

    static func antigravity(_ reading: AgyQuota?, now: TimeInterval, calendar: Calendar) -> [Self] {
        guard let reading, reading.reportedAt <= now, now - reading.reportedAt <= 2 * AgyQuotaMonitor.interval else { return [] }
        let stale = now - reading.reportedAt > AgyQuotaMonitor.interval
        let age = stale ? " · Last read \(ClaudeUsageLimits.remainingText(now - reading.reportedAt)) ago" : ""
        return reading.buckets.map { bucket in
            let short = bucket.window == "weekly" ? "7d" : bucket.window
            let window = bucket.window == "weekly" ? "week" : short
            let remaining = (bucket.resetsAt ?? .infinity) > now ? bucket.fraction.map { $0 * 100 } : nil
            let detail: String
            if remaining == nil {
                detail = "Check /usage in agy."
            } else if let resetsAt = bucket.resetsAt {
                let reset = ClaudeUsageLimits.resetText(resetsAt, now: now, calendar: calendar)
                detail = reset.prefix(1).uppercased() + reset.dropFirst()
            } else {
                detail = "Reset time unavailable"
            }
            return Self(provider: .agy, name: "\(bucket.group) · \(window)", window: short, remaining: remaining,
                        detail: detail + age, tone: remaining == 0 ? .runsOut : .normal, stale: stale)
        }
    }

    static func unavailable(_ provider: CodingAgent) -> Self {
        Self(provider: provider, name: provider.productName, window: "", remaining: nil,
             detail: provider == .agy ? "Check /usage in agy for model-group limits." : "No current plan reading.",
             tone: .normal, stale: false)
    }

    static func lowest(_ balances: [Self]) -> Self? {
        balances.min { ($0.remaining ?? .infinity) < ($1.remaining ?? .infinity) }
    }
}
