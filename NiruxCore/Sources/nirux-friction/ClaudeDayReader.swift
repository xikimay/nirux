import Foundation
import NiruxCore

/// Reads a Claude Code transcript, a session's or a subagent's.
struct ClaudeDayReader: AgentDayReader {
    private var records: DayRecords
    private var usage = ClaudeTranscriptUsageParser.recordingEvents(subagentID: "")
    private var read = AgentDay()
    private var calls: [String: (command: AgentDay.Command, time: TimeInterval)] = [:]
    /// The calls made inside scripts, by the time Claude Code stamped them: about when it reported their script.
    private var scripted: [TimeInterval: [String]] = [:]

    init(_ records: DayRecords) { self.records = records }

    var day: AgentDay {
        var day = read
        day.answers = usage.events
        for (time, ids) in scripted.sorted(by: { $0.key < $1.key }) {
            // A script that times out is itself among its calls.
            let commands = ids.compactMap { calls[$0]?.command }.filter { $0.tool != "REPL" }
            let scripts = read.runs.indices.filter { read.runs[$0].commands.isEmpty }
            if let nearest = scripts.min(by: { distance(to: time, $0) < distance(to: time, $1) }), distance(to: time, nearest) < 10 {
                day.runs[nearest].commands += commands
            } else {
                day.unplaced += commands.count
            }
        }
        return day
    }

    private func distance(to time: TimeInterval, _ run: Int) -> TimeInterval { abs(read.runs[run].span.upperBound - time) }

    mutating func consume(line: Data) {
        for (line, object, time) in records.next(line) {
            usage.consume(line: line)
            switch object["type"] as? String {
            case "assistant": readCalls(object, at: time)
            case "user": readResults(object, at: time)
            case "attachment": readAttachment(object, at: time)
            case "system" where object["subtype"] as? String == "compact_boundary":
                let length = (object["compactMetadata"] as? [String: Any])?["durationMs"] as? Double ?? 0
                read.compactions.append(time - length / 1000..<time)
            default: break
            }
        }
    }

    /// A message a hook brought in while the agent worked comes as an attachment.
    private mutating func readAttachment(_ object: [String: Any], at time: TimeInterval) {
        read.inputs.append(time)
        guard let prompt = (object["attachment"] as? [String: Any])?["prompt"] as? String else { return }
        read.prompts.append(.init(time: time, text: prompt))
    }

    private mutating func readCalls(_ object: [String: Any], at time: TimeInterval) {
        if let error = object["error"] as? String {
            read.cuts.append(.init(time: time, reason: object["apiError"] as? String ?? error))
        }
        for part in Self.parts(object) where part["type"] as? String == "tool_use" {
            guard let id = part["id"] as? String, let tool = part["name"] as? String else { continue }
            let input = part["input"] as? [String: Any] ?? [:]
            let text = ["command", "file_path", "pattern"].lazy.compactMap { input[$0] as? String }.first
                ?? ["skill", "args"].compactMap { input[$0] as? String }.joined(separator: " ")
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
            let failure = event.components(separatedBy: "<error>").dropFirst().first?.components(separatedBy: "</error>").first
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
