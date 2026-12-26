import Foundation
import NiruxCore

/// The day in Markdown: its sessions, then its causes of friction by time and by tokens.
struct FrictionReport {
    static let rows = 25

    let day: String
    let window: DayWindow
    let sources: [SessionSource]
    let sleeps: Spans

    var text: String {
        var friction = Friction(sleeps: sleeps)
        var sessions: [(source: SessionSource, days: [AgentDay])] = []
        for source in sources {
            let days = source.days(in: window)
            for day in days { friction.add(day, session: source.id) }
            sessions.append((source, days))
        }
        let total = sessions.flatMap(\.days).map(tokens).reduce(0, +)
        let causes = friction.sightings
        return [
            "# Friction on \(day)",
            "Tokens are Opus input tokens, at list prices ($4 a million). Rows overlap: don't add them up. "
                + "The Mac slept \(sleeps.overlap(Spans([window.range])).shortDuration); its sleep is only in the \"Mac asleep\" rows.",
            table(["Session", "Id", "Agent", "Worked", "In commands", "Answers", "Tokens", "Compactions", "Sub-agents"],
                  sessions.map { sessionRow($0.source, $0.days, friction, total) }),
            "## By time",
            table(["Time", "Times", "Tokens", "Friction", "What", "Longest"], rows(causes, by: \.seconds, total)),
            "## By tokens",
            table(["Time", "Times", "Tokens", "Friction", "What", "Costliest"], rows(causes.filter { $0.key.kind != .command }, by: \.tokens, total)),
            "## Failures by count",
            table(["Times", "Friction", "What"], failures(causes))
        ].joined(separator: "\n\n")
    }

    private func sessionRow(_ source: SessionSource, _ days: [AgentDay], _ friction: Friction, _ total: Double) -> [String] {
        guard let main = days.first else {
            return [source.title, source.id, source.agent, "**not read**", "", "", "", "", ""]
        }
        return [
            source.title, source.id, source.agent, friction.awake(Answers(main).working).shortDuration,
            friction.awake(main.runs.map(\.span)).shortDuration, "\(main.answers.count)",
            share(days.map(tokens).reduce(0, +), of: total), "\(main.compactions.count)", subagents(days.dropFirst().map(tokens).filter { $0 > 0 }, total)
        ]
    }

    private func subagents(_ tokens: [Double], _ total: Double) -> String {
        tokens.isEmpty ? "" : "\(tokens.count): \(share(tokens.reduce(0, +), of: total))"
    }

    private func rows(_ causes: [Friction.Cause: [Friction.Sighting]], by cost: KeyPath<Friction.Sighting, Double>, _ total: Double) -> [[String]] {
        func sum(_ sightings: [Friction.Sighting], _ cost: KeyPath<Friction.Sighting, Double>) -> Double {
            sightings.reduce(0) { $0 + $1[keyPath: cost] }
        }
        return causes.filter { sum($0.value, cost) > 0 }
            .sorted { (sum($0.value, cost), $1.key.what) > (sum($1.value, cost), $0.key.what) }
            .prefix(Self.rows)
            .map { cause, sightings in
                let worst = sightings.sorted { $0[keyPath: cost] > $1[keyPath: cost] }.prefix(3).map { "\($0.session) \(clock($0.time))" }
                return [
                    sum(sightings, \.seconds).shortDuration, "\(sightings.count)", share(sum(sightings, \.tokens), of: total),
                    cause.kind.rawValue, cause.what, worst.joined(separator: ", ")
                ]
            }
    }

    private func failures(_ causes: [Friction.Cause: [Friction.Sighting]]) -> [[String]] {
        causes.filter { [.stopped, .failed].contains($0.key.kind) }.map { ($0.value.count, $0.key.kind.rawValue, $0.key.what) }
            .sorted { ($0.0, $1.2) > ($1.0, $0.2) }
            .prefix(Self.rows)
            .map { ["\($0.0)", $0.1, $0.2] }
    }

    private func tokens(_ day: AgentDay) -> Double {
        day.answers.reduce(0) { $0 + $1.counts.weighted(model: $1.model) }
    }

    private func share(_ tokens: Double, of total: Double) -> String {
        tokens == 0 ? "" : String(format: "%.2fM (%.0f%%)", tokens / 1_000_000, 100 * tokens / total)
    }

    private func clock(_ time: TimeInterval) -> String {
        Date(timeIntervalSince1970: time).formatted(Date.VerbatimFormatStyle(
            format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .current
        ))
    }

    private func table(_ header: [String], _ rows: [[String]]) -> String {
        ([header, header.map { _ in "---" }] + rows).map { row in
            "| " + row.map { $0.replacing("|", with: "\\|") }.joined(separator: " | ") + " |"
        }.joined(separator: "\n")
    }
}
