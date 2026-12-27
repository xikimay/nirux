import Foundation
import NiruxCore

/// Only an explicit prompt and the final model response can belong to a Lead thread.
/// Tool results, internal messages and interrupted turns cannot supply a reply.
struct AgyLeadReply: TranscriptLineParser {
    private var submitted: TimeInterval?
    private var final: String?

    mutating func consume(line: Data) {
        final = nil
        guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            submitted = nil
            return
        }
        switch entry["type"] as? String {
        case "USER_INPUT":
            submitted = nil
            guard entry["source"] as? String == "USER_EXPLICIT", entry["status"] as? String == "DONE",
                  let at = entry["created_at"] as? String else { return }
            submitted = (try? Date(at, strategy: .iso8601))?.timeIntervalSince1970
        case "PLANNER_RESPONSE":
            guard submitted != nil, entry["source"] as? String == "MODEL", entry["status"] as? String == "DONE",
                  entry["tool_calls"] == nil || (entry["tool_calls"] as? [Any])?.isEmpty == true else { return }
            final = entry["content"] as? String
        default: break
        }
    }

    func reply(in turn: AgentStatusMachine.AgyTurn) -> String? {
        guard let submitted, submitted >= turn.startedAt.rounded(.down), submitted <= turn.saidAt else { return nil }
        return final
    }
}
