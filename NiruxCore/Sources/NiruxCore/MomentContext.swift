import Foundation

/// The reply a fork of a conversation stops at (`--resume-session-at`): its
/// model, and what a question asked as of then sends again: the context its
/// request read, and the reply.
public struct MomentContext: TranscriptLineParser {
    public private(set) var messageID = ""
    public private(set) var model: String?
    /// Input, cache reads, cache writes and output.
    public private(set) var contextTokens: Int?

    public init() {}

    public init(messageID: String) {
        self.messageID = messageID
    }

    public mutating func consume(line: Data) {
        guard contextTokens == nil, !messageID.isEmpty, line.range(of: Data(messageID.utf8)) != nil,
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["uuid"] as? String == messageID, let message = object["message"] as? [String: Any]
        else { return }
        model = message["model"] as? String
        let usage = message["usage"] as? [String: Any] ?? [:]
        contextTokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
            .compactMap { usage[$0] as? Int }.reduce(0, +)
    }
}
