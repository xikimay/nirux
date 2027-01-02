import Foundation
import NiruxCore

/// How a thread's last turn ended, as Codex records it in its rollout.
struct CodexTurnEnd: Equatable {
    /// The plan's limit, not the network's or the servers'.
    let reachedUsageLimit: Bool
    /// Epoch seconds, to the millisecond.
    let at: TimeInterval
    var unverifiedCall = false

    private static let tailBytes = 256 * 1024
    private static let starts: Set<String> = ["task_started", "turn_started"]
    private static let ends: Set<String> = ["task_complete", "turn_complete", "turn_aborted"]

    /// Nil while a turn goes on, and when the file's end doesn't say.
    static func last(inRolloutAt path: String) -> CodexTurnEnd? {
        guard let tail = TranscriptLastMessage.tail(of: path, bytes: tailBytes) else { return nil }
        let lines = tail.data.split(separator: 10)
        for index in lines.indices.reversed() {
            let line = lines[index]
            guard let (object, payload, event) = Self.event(in: line) else { continue }
            if starts.contains(event) { return nil }
            guard ends.contains(event) else { continue }
            let cause = (payload["error"] as? [String: Any])?["codex_error_info"] as? String
            return (object["timestamp"] as? String).flatMap { ISO8601Timestamp.parse($0) }
                .map { CodexTurnEnd(reachedUsageLimit: cause == "usage_limit_exceeded", at: $0,
                                    unverifiedCall: cause == "usage_limit_exceeded" && unverified(lines[..<index], partial: tail.startsMidLine)) }
        }
        return nil
    }

    private static func unverified(_ lines: ArraySlice<Data>, partial: Bool) -> Bool {
        var results = Set<String>()
        for line in lines.reversed() {
            if boundary(in: line) != nil { return false }
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { return true }
            switch payload["type"] as? String {
            case "function_call_output", "custom_tool_call_output":
                if let id = payload["call_id"] as? String { results.insert(id) }
            case "function_call", "custom_tool_call":
                guard let id = payload["call_id"] as? String, results.contains(id) else { return true }
            default: break
            }
        }
        return partial
    }

    /// What the last turn could write, as Codex records it at its start; nil
    /// when the file's end doesn't say.
    static func access(inRolloutAt path: String) -> QuotaAccess.Prior? {
        let marker = Data(#""turn_context""#.utf8)
        guard let tail = TranscriptLastMessage.tail(of: path, bytes: 4 * 1024 * 1024),
              let context = tail.data.split(separator: 10).reversed().lazy
                  .compactMap({ $0.range(of: marker) == nil ? nil : context(in: $0) }).first else { return nil }
        switch (context["sandbox_policy"] as? [String: Any])?["type"] as? String {
        case "read-only": return .readOnly
        case "workspace-write": return .workspaceEdits
        case "danger-full-access": return .auto
        default: return .unknown
        }
    }

    private static func context(in line: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["type"] as? String == "turn_context"
        else { return nil }
        return object["payload"] as? [String: Any]
    }

    /// A turn's start or end; nil for any other line.
    static func boundary(in line: Data) -> (starts: Bool, at: TimeInterval)? {
        guard let (object, _, event) = event(in: line), starts.contains(event) || ends.contains(event),
              let at = (object["timestamp"] as? String).flatMap({ ISO8601Timestamp.parse($0) }) else { return nil }
        return (starts.contains(event), at)
    }

    private static func event(in line: Data) -> (object: [String: Any], payload: [String: Any], name: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["type"] as? String == "event_msg",
              let payload = object["payload"] as? [String: Any], let name = payload["type"] as? String else { return nil }
        return (object, payload, name)
    }

    /// What became of the turn that ran where the reads start.
    struct Parser: TranscriptLineParser {
        /// Nil while it runs.
        private(set) var wasStopped: Bool?
        private(set) var startedAgain = false

        mutating func consume(line: Data) {
            guard let name = CodexTurnEnd.event(in: line)?.name else { return }
            if wasStopped == nil, CodexTurnEnd.ends.contains(name) { wasStopped = name == "turn_aborted" }
            if wasStopped != nil, CodexTurnEnd.starts.contains(name) { startedAgain = true }
        }
    }
}

typealias CodexTurnReader = TranscriptLineReader<CodexTurnEnd.Parser>
