import Foundation
import NiruxCore

/// Reads a Codex rollout. A command that fails there is data for its script, which goes on: none stops a run.
struct CodexDayReader: AgentDayReader {
    private let window: DayWindow
    private var usage = CodexRolloutUsageParser()
    private var read = AgentDay()

    init(_ window: DayWindow) { self.window = window }

    var day: AgentDay {
        var day = read
        day.answers = usage.events.filter { window.range.contains($0.timestamp) }
        return day
    }

    mutating func consume(line: Data) {
        // Every line: the model is named once per turn, maybe the day before.
        usage.consume(line: line)
        guard let (object, time) = window.record(line), let payload = object["payload"] as? [String: Any] else { return }
        switch payload["type"] as? String {
        case "custom_tool_call_output", "function_call_output": read.inputs.append(time)
        case "item_completed": readItem(payload, at: time)
        default: break
        }
    }

    private mutating func readItem(_ payload: [String: Any], at time: TimeInterval) {
        guard let item = payload["item"] as? [String: Any] else { return }
        let start = (payload["started_at_ms"] as? Double).map { min($0 / 1000, time) } ?? time
        switch item["type"] as? String {
        case "CommandExecution":
            let status = item["exit_code"] as? Int ?? 0
            let command = AgentDay.Command(
                tool: "Bash", text: (item["command"] as? [String])?.last ?? "", failure: status == 0 ? nil : "Exit code \(status)"
            )
            read.runs.append(.init(span: start..<time, commands: [command], output: (item["aggregated_output"] as? String)?.count ?? 0))
        case "McpToolCall":
            let command = AgentDay.Command(tool: "mcp__\(item["server"] ?? "")__\(item["tool"] ?? "")", text: "")
            read.runs.append(.init(span: start..<time, commands: [command]))
        case "UserMessage":
            let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            read.inputs.append(time)
            read.prompts.append(.init(time: time, text: text))
        case "ContextCompaction":
            read.compactions.append(time)
        default: break
        }
    }
}
