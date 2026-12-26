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
                Self(id: String(record.sessionID.prefix(8)), title: record.workspaceTitle ?? "—", agent: record.agent,
                     transcripts: transcripts(of: record, codexFolder: codexFolder, files: files))
            }
    }

    private static func transcripts(of record: Record, codexFolder: String, files: FileManager) -> [String] {
        switch record.agent {
        case "claude":
            guard let path = record.transcriptPath, files.isReadableFile(atPath: path) else { return [] }
            let folder = path.dropLast(".jsonl".count) + "/subagents"
            let subagents = (files.enumerator(atPath: String(folder))?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".jsonl") }
            return [path] + subagents.sorted().map { "\(folder)/\($0)" }
        case "codex":
            let rollouts = files.enumerator(atPath: codexFolder)?.allObjects as? [String] ?? []
            return rollouts.filter { $0.hasSuffix("-\(record.sessionID).jsonl") }.map { "\(codexFolder)/\($0)" }
        default:
            return []
        }
    }

    func days(in window: DayWindow) -> [AgentDay] {
        transcripts.map { agent == "codex" ? CodexDayReader.read($0, in: window) : ClaudeDayReader.read($0, in: window) }
    }
}

enum MacSleep {
    /// `2026-12-25 12:03:30 +0100 Sleep … 184 secs`, as `pmset -g log` writes them.
    static func spans(in log: String) -> Spans {
        let format = Date.ParseStrategy(
            format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
            timeZone: .gmt
        )
        return Spans(log.split(separator: "\n").compactMap { line in
            guard let match = line.firstMatch(of: /^(\S+ \S+ \S+) Sleep\s.*?\s(\d+) secs/), let seconds = TimeInterval(match.2),
                  let start = try? Date(String(match.1), strategy: format).timeIntervalSince1970 else { return nil }
            return start..<start + seconds
        })
    }
}
