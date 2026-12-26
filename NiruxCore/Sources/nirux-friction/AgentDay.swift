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
        var output: Int?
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

    // Each holds a little of what came before the day and after it: what began or ended there.
    var runs: [Run] = []
    /// Each at the time it ended.
    var answers: [UsageEvent] = []
    /// When a prompt or a result came in: an answer starts at the last one before it.
    var inputs: [TimeInterval] = []
    var prompts: [Prompt] = []
    var compactions: [Range<TimeInterval>] = []
    var cuts: [Cut] = []
    /// Commands of scripts whose end the transcript doesn't tell.
    var unplaced = 0
}

protocol AgentDayReader: TranscriptLineParser {
    init(_ records: DayRecords)
    var day: AgentDay { get }
}

extension AgentDayReader {
    init() { self.init(DayRecords(0..<0)) }

    static func read(_ path: String, during range: Range<TimeInterval>) -> AgentDay {
        var reader = TranscriptLineReader(path: path, parser: Self(DayRecords(range)))
        while !reader.readAppended() {}
        return reader.parser.day
    }
}

/// Picks a day's records out of a transcript of weeks.
struct DayRecords {
    typealias Record = (line: Data, object: [String: Any], time: TimeInterval)

    /// The lines before the day, and after it, that are read with it.
    static let context = 500
    let range: Range<TimeInterval>
    /// The UTC dates the day touches, as a record's timestamp starts: other lines aren't parsed.
    private let dates: [Data]
    private var before: [Data] = []
    /// How many records after the day were read; nil until one of the day is.
    private var after: Int?

    init(_ range: Range<TimeInterval>) {
        self.range = range
        dates = Set((stride(from: range.lowerBound, to: range.upperBound, by: 3600) + [range.upperBound]).map {
            Date(timeIntervalSince1970: $0).formatted(.iso8601.year().month().day())
        }).map { Data("\"timestamp\":\"\($0)".utf8) }
    }

    /// The records to read now that `line` came: none far from the day.
    mutating func next(_ line: Data) -> [Record] {
        if dates.contains(where: line.contains), let record = Self.record(line), range.contains(record.time) {
            defer { (before, after) = ([], after ?? 0) }
            return before.compactMap(Self.record).filter { $0.time < range.lowerBound } + [record]
        }
        if let count = after, count < Self.context, let record = Self.record(line), record.time >= range.upperBound {
            after = count + 1
            return [record]
        }
        before.append(line)
        if before.count > Self.context { before.removeFirst() }
        return []
    }

    private static func record(_ line: Data) -> Record? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let time = (object["timestamp"] as? String).flatMap(ISO8601Timestamp.parse) else { return nil }
        return (line, object, time)
    }
}
