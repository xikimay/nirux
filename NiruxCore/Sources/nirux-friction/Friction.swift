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
        /// The Mac's sleep taken out, except where it is the cause.
        var spans: Spans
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
    /// The day, up to now if it isn't over.
    let range: Range<TimeInterval>
    let sleeps: Spans

    init(during range: Range<TimeInterval>, sleeps: Spans) {
        self.range = range
        self.sleeps = sleeps
    }

    mutating func add(_ day: AgentDay, session: String) {
        let answers = Answers(day)
        let today = Spans([range])
        var paid: [Cause: Set<Int>] = [:]
        /// `answer` handled it: several that it handles at once share its cost.
        func see(
            _ kind: Kind, _ what: String, at time: TimeInterval, for spans: [Range<TimeInterval>] = [], answer: Int? = nil, tokens: Double = 0
        ) {
            let cause = Cause(kind: kind, what: what)
            let cost = answer.map { range.contains(answers.events[$0].timestamp) && paid[cause, default: []].insert($0).inserted ? answers.cost($0) : 0 }
            sightings[cause, default: []]
                .append(.init(session: session, time: time, spans: Spans(spans).intersection(today).subtracting(sleeps), tokens: cost ?? tokens))
        }

        let runs = day.runs.filter { isToday($0.span) }
        for run in runs where CommandFamily.asksUser(run) { see(.waited, "the user", at: run.span.lowerBound, for: [run.span]) }
        for run in runs where !CommandFamily.asksUser(run) {
            let family = CommandFamily.name(run)
            let next = answers.next(after: run.span.upperBound)
            let slow = CommandFamily.slowName(run)
            see(.command, slow ?? "others", at: run.span.lowerBound, for: [run.span], answer: slow == nil ? nil : next)
            guard range.contains(run.span.upperBound) else { continue }
            let culprit = CommandFamily.culprit(run)
            if let failure = run.failure {
                see(.stopped, CommandFamily.failure(culprit.map { run.commands[$0] }, orElse: failure), at: run.span.upperBound,
                    for: [run.span] + [next.map(answers.span)].compactMap { $0 }, answer: next)
            }
            for (index, command) in run.commands.enumerated() where command.failure != nil && index != culprit {
                see(.failed, CommandFamily.failure(command, orElse: ""), at: run.span.upperBound)
            }
            if let limit = run.commands.compactMap(\.passedLimit).max(), limit >= Self.shortestLimit {
                see(.stopped, "past its \(limit.shortDuration) limit: \(family)", at: run.span.upperBound, for: [run.span])
            }
            if let output = run.output, output > Self.largeOutput {
                see(.output, family, at: run.span.upperBound, 
                    tokens: answers.carried(output / Self.charactersPerToken, during: run.span.upperBound..<range.upperBound))
            }
        }
        for (command, runs) in CommandFamily.slowCommands(runs) where runs.count >= Self.repeats.runs {
            let again = runs.dropFirst()
            guard Spans(again.map(\.span)).subtracting(sleeps).length >= Self.repeats.seconds else { continue }
            for run in again {
                see(.repeated, command, at: run.span.lowerBound, for: [run.span], answer: answers.next(after: run.span.upperBound))
            }
        }
        for compaction in day.compactions where isToday(compaction) {
            let next = answers.next(after: compaction.upperBound)
            see(.context, "compacted", at: compaction.upperBound, for: [compaction] + [next.map(answers.span)].compactMap { $0 }, answer: next)
        }
        for cold in answers.coldWrites where range.contains(cold.time) { see(.context, cold.what, at: cold.time, tokens: cold.tokens) }
        for event in answers.events where range.contains(event.timestamp) && event.counts.cacheRead > Self.heavyContext {
            let tokens = TokenCounts(cacheRead: event.counts.cacheRead - Self.heavyContext).weighted(model: event.model)
            see(.context, "re-read past \(Self.heavyContext / 1000)k", at: event.timestamp, tokens: tokens)
        }
        for cut in day.cuts {
            let next = answers.next(after: cut.time)
            let end = next.map { answers.events[$0].timestamp } ?? max(cut.time, range.upperBound)
            let lost = answers.start(before: cut.time)..<end
            if isToday(lost) { see(.cut, next == nil ? "\(cut.reason), not resumed" : cut.reason, at: cut.time, for: [lost], answer: next) }
        }
        for wait in answers.waits where isToday(wait.asked..<wait.answered) { see(.waited, wait.from, at: wait.asked, for: wait.rests.ranges) }
        let asleep = working(answers).intersection(sleeps)
        if let first = asleep.ranges.first {
            sightings[Cause(kind: .asleep, what: "in the middle of a turn"), default: []]
                .append(.init(session: session, time: first.lowerBound, spans: asleep, tokens: 0))
        }
    }

    func isActive(_ day: AgentDay) -> Bool {
        (day.prompts.map(\.time) + day.answers.map(\.timestamp) + day.cuts.map(\.time)).contains(where: range.contains)
            || (day.runs.map(\.span) + day.compactions).contains(where: isToday)
    }

    func isToday(_ span: Range<TimeInterval>) -> Bool { span.lowerBound < range.upperBound && span.upperBound >= range.lowerBound }

    /// The day's part of an agent's turns, the Mac's sleep included.
    func working(_ answers: Answers) -> Spans { answers.working.intersection(Spans([range])) }
}

extension [Friction.Sighting] {
    /// What overlaps in a session counts once.
    var seconds: TimeInterval {
        Dictionary(grouping: self, by: \.session).values.reduce(0) { $0 + Spans($1.flatMap(\.spans.ranges)).length }
    }

    var tokens: Double { reduce(0) { $0 + $1.tokens } }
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
    var working: Spans {
        Spans(events.indices.map(span) + day.runs.filter { !CommandFamily.asksUser($0) }.map(\.span)
            + day.compactions + day.cuts.map { start(before: $0.time)..<$0.time })
    }

    /// What `tokens` cost once in the context at the start of `range`: written once, then read by each answer until a compaction drops them.
    func carried(_ tokens: Int, during range: Range<TimeInterval>) -> Double {
        let end = day.compactions.first { $0.upperBound > range.lowerBound }?.upperBound ?? .infinity
        let readers = events.filter { $0.timestamp > range.lowerBound && $0.timestamp < min(end, range.upperBound) }
        guard let first = readers.first else { return 0 }
        let isHour = first.counts.hourCacheWrite > 0
        let written = TokenCounts(cacheWrite: tokens, hourCacheWrite: isHour ? tokens : 0).weighted(model: first.model)
        return readers.dropFirst().reduce(written) { $0 + TokenCounts(cacheRead: tokens).weighted(model: $1.model) }
    }

    /// The contexts sent again whole, with no compaction before them.
    var coldWrites: [(what: String, time: TimeInterval, tokens: Double)] {
        zip(events, events.dropFirst()).compactMap { last, event in
            var sent = event.counts
            (sent.output, sent.cacheRead) = (0, 0)
            // Codex reports no cache writes: what it sends again is input.
            if sent.cacheWrite > 0 { sent.input = 0 }
            guard sent.context > Friction.coldWrite, last.contextTokens > Friction.coldWrite,
                  !day.compactions.contains(where: { $0.upperBound > last.timestamp && $0.upperBound < event.timestamp }) else { return nil }
            let rest = event.timestamp - last.timestamp
            let when = rest < 300 ? "within 5 minutes" : rest < 3600 ? "after 5 minutes to 1 hour" : "after more than 1 hour"
            return ("cache lost \(when)", event.timestamp, sent.weighted(model: event.model))
        }
    }

    /// From each question to the parent until its answer, without the work that other messages started in between.
    var waits: [(from: String, asked: TimeInterval, answered: TimeInterval, rests: Spans)] {
        var asks = day.runs.compactMap { run in CommandFamily.question(run).map { (text: $0, time: run.span.upperBound) } }.sorted { $0.time < $1.time }
        var open: [(text: String, time: TimeInterval)] = []
        return day.prompts.sorted { $0.time < $1.time }.compactMap { prompt in
            guard let sender = prompt.text.firstMatch(of: /Answer from (?:the )?"?([^":]+)"?:/)?.1 else { return nil }
            // Asked again in the same words before its answer, it is the same question.
            for ask in asks.prefix(while: { $0.time < prompt.time }) where !open.contains(where: { $0.text == ask.text }) { open.append(ask) }
            asks.removeAll { $0.time < prompt.time }
            guard let asked = open.first?.time else { return nil }
            open.removeFirst()
            return (String(sender), asked, prompt.time, Spans([asked..<prompt.time]).subtracting(working))
        }
    }
}
