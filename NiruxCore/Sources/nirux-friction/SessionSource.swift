import Foundation
import NiruxCore

/// A session of the space's ledger (`sessions.jsonl`), and the transcripts it left.
struct SessionSource {
    private struct Record: Decodable {
        var agent: String
        var sessionID: String
        var workspaceTitle: String?
        var transcriptPath: String?
        var startedAt: TimeInterval
        var lastActivityAt: TimeInterval
    }

    var id: String
    var title: String
    var agent: String
    /// The session's own first, then its subagents'. Empty when none can be read.
    var transcripts: [String]

    /// The sessions active in `range`. The ledger adds a line per change: a session's last one holds.
    static func all(in ledger: Data, during range: Range<TimeInterval>, codexFolder: String, files: FileManager) -> [Self] {
        var records: [String: Record] = [:]
        ledger.forEachLine { line in
            guard let record = try? JSONDecoder().decode(Record.self, from: line) else { return }
            records[record.sessionID] = record
        }
        return records.values.filter { $0.startedAt < range.upperBound && $0.lastActivityAt >= range.lowerBound }
            .sorted { ($0.startedAt, $0.sessionID) < ($1.startedAt, $1.sessionID) }
            .map { record in
                Self(id: shortID(of: record), title: record.workspaceTitle ?? "—", agent: record.agent,
                     transcripts: transcripts(of: record, codexFolder: codexFolder, files: files))
            }
    }

    /// A Codex id starts with its time: sessions started together share it.
    private static func shortID(of record: Record) -> String {
        String(record.agent == "codex" ? record.sessionID.suffix(8) : record.sessionID.prefix(8))
    }

    private static func transcripts(of record: Record, codexFolder: String, files: FileManager) -> [String] {
        switch record.agent {
        case "claude":
            guard let path = record.transcriptPath, files.isReadableFile(atPath: path) else { return [] }
            let folder = path.dropLast(".jsonl".count) + "/subagents"
            let subagents = (files.enumerator(atPath: String(folder))?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jsonl") }
            return [path] + subagents.sorted().map { "\(folder)/\($0)" }
        case "codex":
            let rollouts = (files.enumerator(atPath: codexFolder)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
            let own = rollouts.filter { $0.hasSuffix("-\(record.sessionID).jsonl") }
            // A subagent's first line names the session it works for.
            let mark = Data("\"session_id\":\"\(record.sessionID)\"".utf8)
            let subagents = own.isEmpty ? [] : rollouts.filter { rollout in
                !own.contains(rollout) && (try? FileHandle(forReadingFrom: URL(fileURLWithPath: "\(codexFolder)/\(rollout)")).read(upToCount: 4096))?.contains(mark) == true
            }
            return (own + subagents).map { "\(codexFolder)/\($0)" }
        default:
            return []
        }
    }

    func days(during range: Range<TimeInterval>) -> [AgentDay] {
        transcripts.map { agent == "codex" ? CodexDayReader.read($0, during: range) : ClaudeDayReader.read($0, during: range) }
    }
}

/// The Mac's sleep, as `pmset -g log` tells it.
struct SleepLog {
    let spans: Spans
    /// Where the log begins: it keeps about a week. Nil when it is empty.
    let start: TimeInterval?

    /// `text` holds the log's first line and its Sleep lines: `2026-12-25 12:03:30 +0100 Sleep … 184 secs`.
    init(_ text: String) {
        let format = Date.ParseStrategy(
            format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
            timeZone: .gmt
        )
        func time(_ line: Substring) -> TimeInterval? {
            line.prefixMatch(of: /\S+ \S+ \S+/).flatMap { try? Date(String($0.output), strategy: format).timeIntervalSince1970 }
        }
        let lines = text.split(separator: "\n")
        start = lines.first.flatMap(time)
        spans = Spans(lines.compactMap { line in
            guard let match = line.firstMatch(of: /^\S+ \S+ \S+ Sleep\s.*?\s(\d+) secs/), let seconds = TimeInterval(match.1),
                  let start = time(line) else { return nil }
            return start..<start + seconds
        })
    }
}
