import Foundation
import NiruxCore

/// Reads a Claude Code transcript, a session's or a subagent's.
struct ClaudeDayReader: AgentDayReader {
    private let window: DayWindow
    private var usage = ClaudeTranscriptUsageParser.recordingEvents(subagentID: "")
    private var read = AgentDay()
    private var calls: [String: (command: AgentDay.Command, time: TimeInterval)] = [:]
    /// The calls made inside scripts, by the time Claude Code stamped them: when it reported their script.
    private var scripted: [TimeInterval: [String]] = [:]

    init(_ window: DayWindow) { self.window = window }

    var day: AgentDay {
        var day = read
        day.answers = usage.events
        for index in day.runs.indices {
            let end = day.runs[index].span.upperBound
            let ids = scripted.filter { abs($0.key - end) < 0.01 }.sorted { $0.key < $1.key }.flatMap(\.value)
            // A script that times out is itself among them.
            day.runs[index].commands += ids.compactMap { calls[$0]?.command }.filter { $0.tool != "REPL" }
        }
        return day
    }

    mutating func consume(line: Data) {
        guard let (object, time) = window.record(line) else { return }
        usage.consume(line: line)
        switch object["type"] as? String {
        case "assistant": readCalls(object, at: time)
        case "user": readResults(object, at: time)
        case "attachment": read.inputs.append(time)
        case "system" where object["subtype"] as? String == "compact_boundary": read.compactions.append(time)
        default: break
        }
    }

    private mutating func readCalls(_ object: [String: Any], at time: TimeInterval) {
        if let error = object["error"] as? String {
            read.cuts.append(.init(time: time, reason: object["apiError"] as? String ?? error))
        }
        for part in Self.parts(object) where part["type"] as? String == "tool_use" {
            guard let id = part["id"] as? String, let tool = part["name"] as? String else { continue }
            let input = part["input"] as? [String: Any] ?? [:]
            let text = ["command", "file_path", "skill", "pattern"].lazy.compactMap { input[$0] as? String }.first ?? ""
            calls[id] = (.init(tool: tool, text: text), time)
            if object["isVirtual"] as? Bool == true { scripted[time, default: []].append(id) }
        }
    }

    private mutating func readResults(_ object: [String: Any], at time: TimeInterval) {
        let isScripted = object["isVirtual"] as? Bool == true
        let detail = object["toolUseResult"] as? [String: Any]
        if !isScripted { read.inputs.append(time) }
        if object["origin"] is [String: Any] {
            read.prompts.append(.init(time: time, text: Self.text((object["message"] as? [String: Any])?["content"])))
        }
        for part in Self.parts(object) where part["type"] as? String == "tool_result" {
            guard let id = part["tool_use_id"] as? String, let call = calls[id] else { continue }
            let text = Self.text(part["content"])
            let failure = part["is_error"] as? Bool == true ? text : nil
            let passedLimit = (detail?["timedOutAfterMs"] as? Double).map { $0 / 1000 }
            calls[id]?.command.failure = failure
            calls[id]?.command.passedLimit = passedLimit
            if isScripted || detail?["asyncDispatched"] as? Bool == true { continue }
            if call.command.tool == "Poll" {
                read.runs += Self.scripts(in: text)
            } else if let command = calls[id]?.command {
                let commands = command.tool == "REPL" ? [] : [command]
                read.runs.append(.init(span: min(call.time, time)..<time, commands: commands, output: text.count, failure: failure))
            }
        }
    }

    /// The scripts whose end a Poll brought: `<event kind="repl-eval" at="…" ms="…" status="settled">`.
    static func scripts(in text: String) -> [AgentDay.Run] {
        text.components(separatedBy: "<event ").dropFirst().compactMap { event in
            let tag = event.prefix { $0 != ">" }
            let fields = Dictionary(tag.matches(of: /(\w+)="([^"]*)"/).map { (String($0.1), String($0.2)) }) { first, _ in first }
            guard fields["kind"] == "repl-eval", fields["status"] == "settled", let length = fields["ms"].flatMap(Double.init),
                  let end = fields["at"].flatMap(ISO8601Timestamp.parse) else { return nil }
            let failure = event.range(of: "<error>").map { String(event[$0.upperBound...].prefix(400)) }
            return .init(span: end - length / 1000..<end, commands: [], output: event.count, failure: failure)
        }
    }

    private static func parts(_ object: [String: Any]) -> [[String: Any]] {
        (object["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
    }

    private static func text(_ content: Any?) -> String {
        content as? String ?? (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}
