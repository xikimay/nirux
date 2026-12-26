import Foundation
import NiruxCore

/// What one agent did in a day. Each agent's transcript has its own reader; the analysis reads only this.
struct AgentDay {
    struct Command {
        var tool: String
        var text: String
        var failure: String?
        /// The limit it ran past, which sent it to the background.
        var passedLimit: TimeInterval?
    }

    /// A tool call, or a script of several, whose commands then have no times of their own.
    struct Run {
        var span: Range<TimeInterval>
        var commands: [Command]
        /// The characters it put in the context.
        var output = 0
        /// Why it stopped before its end.
        var failure: String?
    }

    struct Prompt {
        var time: TimeInterval
        var text: String
    }

    /// An answer that the API, the sign-in or the Mac's sleep cut short.
    struct Cut {
        var time: TimeInterval
        var reason: String
    }

    var runs: [Run] = []
    /// Each at the time it ended.
    var answers: [UsageEvent] = []
    /// When a prompt or a result came in: an answer starts at the last one before it.
    var inputs: [TimeInterval] = []
    var prompts: [Prompt] = []
    var compactions: [TimeInterval] = []
    var cuts: [Cut] = []
}

protocol AgentDayReader: TranscriptLineParser {
    init(_ window: DayWindow)
    var day: AgentDay { get }
}

extension AgentDayReader {
    init() { self.init(DayWindow(0..<0)) }

    static func read(_ path: String, in window: DayWindow) -> AgentDay {
        var reader = TranscriptLineReader(path: path, parser: Self(window))
        while !reader.readAppended() {}
        return reader.parser.day
    }
}

/// Picks a day's records out of a transcript of weeks.
struct DayWindow {
    let range: Range<TimeInterval>
    /// The UTC dates the day touches, as a record's timestamp starts: other lines aren't parsed.
    private let dates: [Data]

    init(_ range: Range<TimeInterval>) {
        self.range = range
        dates = Set([range.lowerBound, range.upperBound].map { Date(timeIntervalSince1970: $0).formatted(.iso8601.year().month().day()) })
            .map { Data("\"timestamp\":\"\($0)".utf8) }
    }

    func record(_ line: Data) -> (object: [String: Any], time: TimeInterval)? {
        guard dates.contains(where: line.contains),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let time = (object["timestamp"] as? String).flatMap(ISO8601Timestamp.parse), range.contains(time) else { return nil }
        return (object, time)
    }
}
