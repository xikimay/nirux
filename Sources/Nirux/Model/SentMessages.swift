import Foundation
import NiruxCore

/// The messages the user sent an agent, as its transcript records them: what
/// it says another agent, a hook or a tool wrote never counts. Pasted text
/// Claude marks is left out; `TypedInput` tells the rest.
struct SentMessageParser: TranscriptLineParser {
    /// One more than a request reaches: its time ends the message before.
    private static let kept = KeepRequest.reach + 1
    var agent = CodingAgent.claude
    private(set) var messages: [SentMessage] = []

    mutating func consume(line: Data) {
        let message = switch agent {
        case .claude: Self.claude(line)
        case .codex: Self.codex(line)
        case .agy, .grok, .gemini, .opencode: SentMessage?.none
        }
        if let message { messages = (messages + [message]).suffix(Self.kept) }
    }

    /// `tailBytes`: how far back a message can be, past long tool results.
    static func messages(to agent: CodingAgent, transcriptAt path: String, tailBytes: Int = 64 << 20) -> [SentMessage] {
        var reader = TranscriptLineReader(path: path, parser: Self(agent: agent), tailBytes: tailBytes, maxLineBytes: tailBytes)
        _ = reader.readAppended(budget: tailBytes)
        return reader.parser.messages
    }

    private static func claude(_ line: Data) -> SentMessage? {
        guard line.range(of: Data(#""origin":{"#.utf8)) != nil, let object = Self.object(line) else { return nil }
        let attachment = object["attachment"] as? [String: Any]
        guard ((object["origin"] ?? attachment?["origin"]) as? [String: Any])?["kind"] as? String == "human" else { return nil }
        let content = (object["message"] as? [String: Any])?["content"] ?? attachment?["prompt"]
        let sources = (content as? [[String: Any]] ?? []).filter { $0["type"] as? String == "image" }.compactMap { $0["source"] as? [String: Any] }
        let picture = (sources.last?["data"] as? String).flatMap { Data(base64Encoded: $0) }.map(SentMessage.Picture.data)
        let said = TranscriptSearch.message(in: object).flatMap { $0.role == .user ? $0 : nil }
        guard let at = said?.timestamp ?? date(object["timestamp"]), said != nil || picture != nil else { return nil }
        let text = (said?.text ?? "").replacingOccurrences(
            of: #"(?s)<pasted_content\b[^>]*>.*?</pasted_content[^>]*>"#, with: "\n", options: .regularExpression
        )
        return SentMessage(text: text, at: at.timeIntervalSince1970, picture: picture)
    }

    private static func codex(_ line: Data) -> SentMessage? {
        guard let (item, texts) = CloudStepParser.codexItem(line), item["type"] as? String == "UserMessage",
              let at = date(object(line)?["timestamp"]) else { return nil }
        let picture = (item["content"] as? [[String: Any]] ?? []).last { $0["type"] as? String == "local_image" }?["path"] as? String
        return SentMessage(text: texts.joined(separator: "\n"), at: at.timeIntervalSince1970, picture: picture.map(SentMessage.Picture.file))
    }

    private static func object(_ line: Data) -> [String: Any]? { line.withUnsafeBytes(TranscriptSearch.object) }

    private static func date(_ value: Any?) -> Date? { (value as? String).flatMap(TranscriptSearch.date) }
}
