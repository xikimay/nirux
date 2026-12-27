import Foundation
@testable import nirux_friction

/// Invented transcript lines, at seconds after 2026-11-20 10:00 UTC.
enum Transcript {
    static let start: TimeInterval = 1_795_168_800
    static let day = start - 36_000..<start + 50_400

    static func claude(_ lines: [String]) -> AgentDay {
        read(lines, with: ClaudeDayReader(DayRecords(day)))
    }

    static func read(_ lines: [String], with reader: some AgentDayReader) -> AgentDay {
        var reader = reader
        for line in lines { reader.consume(line: Data(line.utf8)) }
        return reader.day
    }

    static func stamp(_ seconds: TimeInterval) -> String {
        Date(timeIntervalSince1970: start + seconds).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func call(_ id: String, _ tool: String, _ input: [String: String] = [:], at seconds: TimeInterval, scripted: Bool = false) -> String {
        line(seconds, "assistant", ["isVirtual": scripted], message: [
            "id": "call-\(id)", "content": [["type": "tool_use", "id": id, "name": tool, "input": input]]
        ])
    }

    static func result(
        _ id: String, _ text: String = "", at seconds: TimeInterval, scripted: Bool = false, failed: Bool = false, detail: [String: Any] = [:]
    ) -> String {
        line(seconds, "user", ["isVirtual": scripted, "toolUseResult": detail], message: [
            "content": [["type": "tool_result", "tool_use_id": id, "content": text, "is_error": failed]]
        ])
    }

    static func answer(
        _ id: String, at seconds: TimeInterval, input: Int = 1, cacheWrite: Int = 0, cacheRead: Int = 0
    ) -> String {
        line(seconds, "assistant", [:], message: [
            "id": id, "model": "claude-opus-5-6", "content": [["type": "text", "text": "ok"]],
            "usage": ["input_tokens": input, "output_tokens": 0, "cache_creation_input_tokens": cacheWrite, "cache_read_input_tokens": cacheRead]
        ])
    }

    static func prompt(_ text: String, at seconds: TimeInterval) -> String {
        line(seconds, "user", ["origin": ["kind": "human"]], message: ["content": text])
    }

    /// A script sent at `start` whose end a Poll brings, with the commands Claude Code then says it ran.
    static func script(
        _ id: String, from start: TimeInterval, to end: TimeInterval, commands: [String], failures: [Int: String] = [:],
        stamped: TimeInterval = 0, report: String = "<result>0</result>"
    ) -> [String] {
        let length = Int((end - start) * 1000)
        let event = "<event nonce=\"n\" kind=\"repl-eval\" at=\"\(stamp(end))\" eval=\"1\" ms=\"\(length)\" status=\"settled\">\(report)</event>"
        return [
            call(id, "REPL", at: start), result(id, "(dispatched #1)", at: start, detail: ["asyncDispatched": true]),
            call("\(id)-poll", "Poll", at: start)
        ] + commands.enumerated().flatMap { index, command in
            [
                call("\(id)-\(index)", "Bash", ["command": command], at: end + stamped, scripted: true),
                result("\(id)-\(index)", failures[index] ?? "", at: end + stamped, scripted: true, failed: failures[index] != nil)
            ]
        } + [result("\(id)-poll", event, at: end)]
    }

    static func line(_ seconds: TimeInterval, _ type: String, _ fields: [String: Any], message: [String: Any] = [:]) -> String {
        let object = fields.merging(["type": type, "timestamp": stamp(seconds), "message": message]) { $1 }
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data ?? Data(), as: UTF8.self)
    }
}
