import Foundation

/// What the Usage window calls tasks and spaces.
struct UsageNames: Equatable {
    struct Task: Equatable {
        var title: String
        var isLead = false
    }

    var tasks: [String: Task] = [:]
    var spaces: [String: String] = [:]
}

enum UsageBreakdown: String, CaseIterable {
    case agents = "Agents"
    case tasks = "Tasks"
    case spaces = "Spaces"
    case causes = "Causes"

    struct Row: Equatable {
        var title: String
        var tokens: Double
        var detail: String? = nil
        var points: Double? = nil
        var source: UsageReport.Source? = nil
    }

    static func name(of source: UsageReport.Source) -> String {
        switch source {
        case .claude: "Claude Code"
        case .subagents: "Claude subagents"
        case .codex: "Codex"
        case .agy: "Antigravity"
        case .nirux: "Nirux’s own runs"
        }
    }

    func rows(_ period: UsageReport.Period, names: UsageNames, week: UsageWeek?) -> [Row] {
        switch self {
        case .agents:
            return UsageReport.Source.allCases.compactMap { source in
                period.sources[source].map { Row(title: Self.name(of: source), tokens: $0.weightedTokens, source: source) }
            }.sorted { $0.tokens > $1.tokens }
        case .tasks:
            let ranked = period.tasks.sorted { ($0.value.weightedTokens, $1.key) > ($1.value.weightedTokens, $0.key) }
            let rows = ranked.prefix(12).map { id, summary in
                let peak = summary.peakContextTokens
                let count = summary.subagents.count
                let details = [
                    peak > 0 ? "Peak context \(UsageText.tokens(peak))" : nil,
                    count > 0 ? "\(count) subagent\(count == 1 ? "" : "s")" : nil
                ].compactMap { $0 }
                return Row(title: names.tasks[id]?.title ?? "Closed task", tokens: summary.weightedTokens,
                           detail: details.isEmpty ? nil : details.joined(separator: " · "), points: week?.points[id])
            }
            return includingRest(rows, of: period, title: ranked.count > rows.count ? "Other tasks and sessions" : "Outside tasks")
        case .spaces:
            let rows = period.spaces.sorted { ($0.value.weightedTokens, $1.key) > ($1.value.weightedTokens, $0.key) }.map { id, summary in
                Row(title: names.spaces[id] ?? "Removed space", tokens: summary.weightedTokens)
            }
            return includingRest(rows, of: period, title: "Outside spaces")
        case .causes:
            let total = period.total
            let leads = period.tasks.filter { names.tasks[$0.key]?.isLead == true }.values.reduce(0) { $0 + $1.weightedTokens }
            func saves(_ tokens: Double, _ how: String) -> String? {
                tokens >= 1 ? "\(how) saves ≈ \(UsageText.share(tokens, of: total.weightedTokens))" : nil
            }
            return [
                Row(title: "Context past \(UsageText.tokens(UsageSummary.heavyContextTokens))", tokens: total.heavyContextWeightedTokens,
                    detail: saves(total.heavyContextExcessWeightedTokens, "Compacting there")),
                Row(title: "Subagents (\(total.subagents.count))", tokens: total.subagentWeightedTokens,
                    detail: "Past \(SidebarTaskUsage.subagentSoftCap) in a session, tasks cost less"),
                Row(title: "Cold cache rewrites (\(total.coldRewrites))", tokens: total.coldRewriteWeightedTokens,
                    detail: saves(total.coldRewriteWeightedTokens, "A fresh start after an idle hour")),
                Row(title: "Leads", tokens: leads)
            ].filter { $0.tokens >= 0.5 }.sorted { $0.tokens > $1.tokens }
        }
    }

    private func includingRest(_ rows: [Row], of period: UsageReport.Period, title: String) -> [Row] {
        let rest = period.total.weightedTokens - rows.reduce(0) { $0 + $1.tokens }
        return rest >= 1 ? rows + [Row(title: title, tokens: rest)] : rows
    }

    static func counts(_ total: UsageSummary) -> String {
        func count(_ value: Int, _ noun: String) -> String { "\(value.formatted()) \(noun)\(value == 1 ? "" : "s")" }
        return count(total.calls, "response") + " · " + count(total.sessions.count, "session")
    }
}
