import Foundation

/// The reply a fork of a conversation stops at (`--resume-session-at`): its
/// model, and what a question asked as of then sends again: the context its
/// request read, and the reply.
public struct MomentContext: TranscriptLineParser {
    public private(set) var messageID = ""
    private var messageIDBytes = Data()
    public private(set) var model: String?
    /// Input, cache reads, cache writes and output.
    public private(set) var contextTokens: Int?

    public init() {}

    public init(messageID: String) {
        self.messageID = messageID
        self.messageIDBytes = Data(messageID.utf8)
    }

    public mutating func consume(line: Data) {
        guard contextTokens == nil, !messageIDBytes.isEmpty, line.contains(messageIDBytes),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["uuid"] as? String == messageID, let message = object["message"] as? [String: Any]
        else { return }
        model = message["model"] as? String
        let usage = message["usage"] as? [String: Any] ?? [:]
        contextTokens = (usage["input_tokens"] as? Int ?? 0)
            + (usage["cache_creation_input_tokens"] as? Int ?? 0)
            + (usage["cache_read_input_tokens"] as? Int ?? 0)
            + (usage["output_tokens"] as? Int ?? 0)
    }
}
