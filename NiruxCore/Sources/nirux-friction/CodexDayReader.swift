import Foundation
import NiruxCore

/// Reads a Codex rollout. A command that fails there is data for its script, which goes on: none stops a run.
struct CodexDayReader: AgentDayReader {
    private var records: DayRecords
    private var usage = CodexRolloutUsageParser()
    private var read = AgentDay()
    /// When the model wrote something.
    private var written: [TimeInterval] = []

    init(_ records: DayRecords) { self.records = records }

    var day: AgentDay {
        var day = read
        let counted = [-.infinity] + usage.events.map(\.timestamp)
        day.answers = zip(counted, usage.events).map { last, event in
            // The count of an answer's tokens comes after the result of the call it made.
            var event = event
            event.timestamp = written.last { $0 > last && $0 <= event.timestamp } ?? event.timestamp
            return event
        }
        return day
    }

    mutating func consume(line: Data) {
        // Every line: the model is named once per turn, maybe days before.
        usage.consume(line: line)
        for (_, object, time) in records.next(line) {
            guard let payload = object["payload"] as? [String: Any] else { continue }
            switch payload["type"] as? String {
            case "custom_tool_call", "function_call", "reasoning": written.append(time)
            case "message" where payload["role"] as? String == "assistant": written.append(time)
            case "custom_tool_call_output", "function_call_output": readOutput(payload["output"], at: time)
            case "item_completed": readItem(payload, at: time)
            default: break
            }
        }
    }

    /// What the model reads of the commands a script ran: not all they printed.
    private mutating func readOutput(_ output: Any?, at time: TimeInterval) {
        read.inputs.append(time)
        let text = output as? String ?? (output as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
        if read.runs.isEmpty || read.runs.last?.output != nil { read.runs.append(.init(span: time..<time, commands: [])) }
        read.runs[read.runs.count - 1].output = text.count
    }

    private mutating func readItem(_ payload: [String: Any], at time: TimeInterval) {
        guard let item = payload["item"] as? [String: Any] else { return }
        let start = (payload["started_at_ms"] as? Double).map { min($0 / 1000, time) } ?? time
        switch item["type"] as? String {
        case "CommandExecution":
            let command = AgentDay.Command(tool: "Bash", text: (item["command"] as? [String])?.last ?? "", failure: Self.failure(item))
            read.runs.append(.init(span: start..<time, commands: [command]))
        case "McpToolCall":
            let command = AgentDay.Command(tool: "mcp__\(item["server"] ?? "")__\(item["tool"] ?? "")", text: "", failure: Self.failure(item))
            read.runs.append(.init(span: start..<time, commands: [command]))
        case "Extension":
            let command = AgentDay.Command(tool: item["kind"] as? String ?? "Extension", text: "", failure: Self.failure(item))
            read.runs.append(.init(span: start..<time, commands: [command]))
        case "UserMessage":
            let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            read.inputs.append(time)
            read.prompts.append(.init(time: time, text: text))
        case "ContextCompaction":
            read.compactions.append(start..<time)
        default: break
        }
    }

    private static func failure(_ item: [String: Any]) -> String? {
        if let code = item["exit_code"] as? Int, code != 0 { return "Exit code \(code)" }
        guard item["status"] as? String == "failed" else { return nil }
        let content = (item["result"] as? [String: Any])?["content"] as? [[String: Any]]
        return (item["error"] as? [String: Any])?["message"] as? String ?? content?.first?["text"] as? String ?? "failed"
    }
}
