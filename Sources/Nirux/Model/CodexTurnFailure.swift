import Foundation
import NiruxCore

/// How a thread's last turn failed, as Codex records it in its rollout.
struct CodexTurnFailure: Equatable {
    /// The plan's limit, not the network's or the servers'.
    let reachedUsageLimit: Bool
    /// Epoch seconds.
    let failedAt: TimeInterval

    private static let tailBytes = 256 * 1024
    private static let turnEvents: Set<String> = ["task_started", "turn_started", "task_complete", "turn_complete", "turn_aborted"]

    /// Nil once another turn started, when the last one ended well or was
    /// interrupted, and when the file's end doesn't say.
    static func last(inRolloutAt path: String) -> CodexTurnFailure? {
        guard let tail = TranscriptLastMessage.tail(of: path, bytes: tailBytes) else { return nil }
        for line in tail.data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], object["type"] as? String == "event_msg",
                  let payload = object["payload"] as? [String: Any], let event = payload["type"] as? String, turnEvents.contains(event)
            else { continue }
            guard let error = payload["error"] as? [String: Any],
                  let failedAt = (object["timestamp"] as? String).flatMap({ ISO8601Timestamp.parse($0) }) else { return nil }
            return CodexTurnFailure(reachedUsageLimit: error["codex_error_info"] as? String == "usage_limit_exceeded", failedAt: failedAt)
        }
        return nil
    }
}
