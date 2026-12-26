import Foundation
import NiruxCore

/// What slowed the day's sessions down, one row per cause. Rows overlap: a test that failed counts in the tests' time too.
struct Friction {
    enum Kind: String {
        case command = "Commands", repeated = "Same command again", stopped = "Stopped on a failure", failed = "Failed, went on"
        case output = "Large output", context = "Context", cut = "Answer cut", asleep = "Mac asleep", waited = "Waited for an answer"
    }

    struct Cause: Hashable {
        var kind: Kind
        var what: String
    }

    struct Sighting {
        var session: String
        var time: TimeInterval
        var seconds: TimeInterval
        /// What it cost, in Opus input tokens (`TokenCounts.weighted`).
        var tokens: Double
    }

    /// Characters past which an output is large: about 5,000 tokens.
    static let largeOutput = 20_000
    static let charactersPerToken = 4
    /// A cache write this big re-sends a context the cache had lost.
    static let coldWrite = 100_000
    static let heavyContext = 200_000
    /// A repeated command counts from this many runs, and this much time after its first.
    static let repeats = (runs: 3, seconds: 60.0)
    /// A shorter limit is a script's own way to look in on a command.
    static let shortestLimit: TimeInterval = 60

    private(set) var sightings: [Cause: [Sighting]] = [:]
    let sleeps: Spans

    init(sleeps: Spans) { self.sleeps = sleeps }

    mutating func add(_ day: AgentDay, session: String) {
        let answers = Answers(day)
        func see(_ kind: Kind, _ what: String, at time: TimeInterval, for spans: [Range<TimeInterval>] = [], tokens: Double = 0) {
            sightings[Cause(kind: kind, what: what), default: []]
                .append(.init(session: session, time: time, seconds: awake(spans), tokens: tokens))
        }

        for run in day.runs {
            let family = CommandFamily.name(run)
            let next = answers.next(after: run.span.upperBound)
            let handled = next.map(answers.span)
            let slow = CommandFamily.slowName(run)
            see(.command, slow ?? "others", at: run.span.lowerBound, for: [run.span], tokens: slow == nil ? 0 : next.map(answers.cost) ?? 0)
            let failed = run.commands.filter { $0.failure != nil }
            if let failure = run.failure {
                see(.stopped, CommandFamily.failure(failed.last, orElse: failure), at: run.span.upperBound,
                    for: [run.span] + [handled].compactMap { $0 }, tokens: next.map(answers.cost) ?? 0)
            }
            for command in run.failure == nil ? failed : failed.dropLast() {
                see(.failed, CommandFamily.failure(command, orElse: ""), at: run.span.upperBound)
            }
            if let limit = run.commands.compactMap(\.passedLimit).max(), limit >= Self.shortestLimit {
                see(.stopped, "past its \(limit.shortDuration) limit: \(family)", at: run.span.upperBound, for: [run.span])
            }
            if run.output > Self.largeOutput {
                see(.output, family, at: run.span.upperBound, tokens: answers.carried(run.output / Self.charactersPerToken, from: run.span.upperBound))
            }
        }
        for (command, runs) in CommandFamily.slowCommands(day.runs) where runs.count >= Self.repeats.runs {
            let again = runs.dropFirst()
            guard awake(again.map(\.span)) >= Self.repeats.seconds else { continue }
            for run in again {
                let tokens = answers.next(after: run.span.upperBound).map(answers.cost) ?? 0
                see(.repeated, command, at: run.span.lowerBound, for: [run.span], tokens: tokens)
            }
        }
        for time in day.compactions {
            guard let next = answers.next(after: time) else { continue }
            see(.context, "compacted", at: time, for: [answers.span(next)], tokens: answers.cost(next))
        }
        for cold in answers.coldWrites { see(.context, cold.what, at: cold.time, tokens: cold.tokens) }
        for event in answers.events where event.counts.cacheRead > Self.heavyContext {
            let tokens = TokenCounts(cacheRead: event.counts.cacheRead - Self.heavyContext).weighted(model: event.model)
            see(.context, "re-read past \(Self.heavyContext / 1000)k", at: event.timestamp, tokens: tokens)
        }
        for cut in day.cuts {
            let next = answers.next(after: cut.time)
            let end = next.map { answers.events[$0].timestamp } ?? cut.time
            see(.cut, cut.reason, at: cut.time, for: [answers.start(before: cut.time)..<end], tokens: next.map(answers.cost) ?? 0)
        }
        for wait in answers.waits { see(.waited, wait.from, at: wait.span.lowerBound, for: [wait.span]) }
        let slept = Spans(answers.working).overlap(sleeps)
        if slept > 0, let first = sleeps.ranges.first(where: { Spans([$0]).overlap(Spans(answers.working)) > 0 }) {
            sightings[Cause(kind: .asleep, what: "in the middle of a turn"), default: []]
                .append(.init(session: session, time: first.lowerBound, seconds: slept, tokens: 0))
        }
    }

    /// Their time without the Mac's sleep.
    func awake(_ ranges: [Range<TimeInterval>]) -> TimeInterval {
        let spans = Spans(ranges)
        return spans.length - spans.overlap(sleeps)
    }
}

/// An agent's answers, and what came between them.
struct Answers {
    let events: [UsageEvent]
    private let day: AgentDay
    /// Sorted: some records come later in the file than their time.
    private let inputs: [TimeInterval]

    init(_ day: AgentDay) {
        self.day = day
        events = day.answers.sorted { $0.timestamp < $1.timestamp }
        inputs = day.inputs.sorted()
    }

    func next(after time: TimeInterval) -> Int? { events.firstIndex { $0.timestamp > time } }

    func cost(_ index: Int) -> Double { events[index].counts.weighted(model: events[index].model) }

    /// From the last thing that came in before it to its end.
    func span(_ index: Int) -> Range<TimeInterval> { start(before: events[index].timestamp)..<events[index].timestamp }

    func start(before time: TimeInterval) -> TimeInterval { inputs.last { $0 <= time } ?? time }

    /// The agent's turns: its answers and its commands.
    var working: [Range<TimeInterval>] {
        events.indices.map(span) + day.runs.map(\.span) + day.cuts.map { start(before: $0.time)..<$0.time }
    }

    /// What `tokens` cost once in the context at `time`: written once, then read by each answer until a compaction drops them.
    func carried(_ tokens: Int, from time: TimeInterval) -> Double {
        let end = day.compactions.first { $0 > time } ?? .infinity
        let readers = events.filter { $0.timestamp > time && $0.timestamp < end }
        guard let first = readers.first else { return 0 }
        let isHour = first.counts.hourCacheWrite > 0
        let written = TokenCounts(cacheWrite: tokens, hourCacheWrite: isHour ? tokens : 0).weighted(model: first.model)
        return readers.dropFirst().reduce(written) { $0 + TokenCounts(cacheRead: tokens).weighted(model: $1.model) }
    }

    /// The contexts sent again whole, with no compaction before them.
    var coldWrites: [(what: String, time: TimeInterval, tokens: Double)] {
        zip(events, events.dropFirst()).compactMap { last, event in
            let counts = event.counts
            guard counts.cacheWrite > Friction.coldWrite,
                  !day.compactions.contains(where: { $0 > last.timestamp && $0 < event.timestamp }) else { return nil }
            let rest = event.timestamp - last.timestamp
            let when = rest < 300 ? "within 5 minutes" : rest < 3600 ? "after 5 minutes to 1 hour" : "after more than 1 hour"
            let written = TokenCounts(cacheWrite: counts.cacheWrite, hourCacheWrite: counts.hourCacheWrite)
            return ("cache lost \(when)", event.timestamp, written.weighted(model: event.model))
        }
    }

    /// The rests that a question of the agent's opened and a prompt ended.
    var waits: [(from: String, span: Range<TimeInterval>)] {
        zip([AgentDay.Prompt(time: -.infinity, text: "")] + day.prompts, day.prompts).compactMap { last, prompt in
            let turn = day.runs.filter { $0.span.lowerBound > last.time && $0.span.upperBound <= prompt.time }
            guard turn.contains(where: { $0.commands.contains(where: CommandFamily.asks) }) else { return nil }
            let rested = max(turn.map(\.span.upperBound).max() ?? 0, events.last { $0.timestamp <= prompt.time }?.timestamp ?? 0)
            let sender = prompt.text.firstMatch(of: /Answer from "([^"]+)"/).map { String($0.1) }
            return (sender ?? "another message came first", rested..<prompt.time)
        }
    }
}
