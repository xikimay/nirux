import Foundation

/// The agent's latest words in a Claude Code transcript (one JSON object per
/// line, read as TranscriptSearch reads it): what the Lead's `read_task`
/// returns.
enum TranscriptLastMessage {
    /// Read from the end of the file, where the last message is: a few
    /// tool outputs after it fit, a huge one may cut it.
    static let tailBytes = 4 * 1024 * 1024

    /// What the end of a transcript says since its newest prompt.
    enum Reading: Equatable, Sendable {
        /// The agent's last message since the newest prompt.
        case message(TranscriptSearch.Message)
        /// The newest prompt, which the agent hasn't answered with text yet.
        case unanswered(prompt: TranscriptSearch.Message)
        /// The window read holds neither, past its start: tool output
        /// fills it.
        case noText
    }

    /// The reading of the transcript at `path`; nil when it can't be read,
    /// or holds neither a prompt nor a message (a conversation not started).
    static func read(path: String, tailBytes: Int = tailBytes) -> Reading? {
        tail(of: path, bytes: tailBytes).flatMap { last(in: $0.data, startsMidLine: $0.startsMidLine) }
    }

    /// The last `bytes` of the file at `path` past `offset`, and one more,
    /// which says whether they start a line.
    static func tail(of path: String, bytes: Int, from offset: UInt64 = 0) -> (data: Data, startsMidLine: Bool)? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let first = max(offset, size > UInt64(bytes) ? size - UInt64(bytes) : 0)
        let start = first > 0 ? first - 1 : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        return (data, start > 0)
    }

    /// The size of the file at `path`, 0 when it can't be read.
    static func size(of path: String) -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// What `read_task` quotes of `reading`, and how many lines it withheld:
    /// a whole answer within its bound, the start of a prompt. Withheld
    /// before the cut: a value without its name no longer looks like a secret.
    static func quote(_ reading: Reading) -> (text: String?, withheld: Int) {
        switch reading {
        case .message(let message):
            let (text, withheld) = withholdingSecrets(message.text)
            return (TurnEndText.excerpt(text, limit: LeadTools.maxReadLength, headLength: LeadTools.maxReadLength / 4), withheld)
        case .unanswered(let prompt):
            let first = prompt.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let line = AgentText.clean(first, maxLength: first.count) ?? ""
            return (AgentText.clean(TaskResumeHandover.withholdingSecrets(line), maxLength: 200), 0)
        case .noText:
            return (nil, 0)
        }
    }

    /// `text` with each line that holds a secret replaced (a private key's
    /// block whole: its lines after the first hold none), and how many were.
    static func withholdingSecrets(_ text: String) -> (text: String, withheld: Int) {
        guard HistorySearch.holdsOrAssignsSecret(text) else { return (text, 0) }
        var withheld = 0
        var inKey = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let secret = inKey || HistorySearch.holdsOrAssignsSecret(line)
            if secret, line.contains("-----BEGIN") { inKey = true }
            if inKey, line.contains("-----END") { inKey = false }
            guard secret else { return line }
            withheld += 1
            return "[withheld: it looks like a secret]"
        }
        return (lines.joined(separator: "\n"), withheld)
    }

    /// The main thread's last assistant message with text after the newest
    /// prompt: the text of every line of it (Claude writes one line per
    /// part), in order. Tool output isn't parsed; Claude Code's own
    /// placeholders ("No response requested.") aren't the agent's words.
    static func last(in data: Data, startsMidLine: Bool = false) -> Reading? {
        var found: (id: String?, message: TranscriptSearch.Message)?
        var parts: [String] = []
        for line in lines(of: data, startsMidLine: startsMidLine).reversed() {
            guard let object = line.withUnsafeBytes({ $0.isEmpty || TranscriptSearch.isToolResult($0) ? nil : TranscriptSearch.object($0) })
            else { continue }
            if let prompt = TranscriptSearch.message(in: object), prompt.role == .user {
                guard found != nil else { return .unanswered(prompt: prompt) }
                break
            }
            guard object["type"] as? String == "assistant", !TranscriptSearch.isAside(object) else { continue }
            let body = object["message"] as? [String: Any]
            guard body?["model"] as? String != "<synthetic>" else { continue }
            let id = body?["id"] as? String
            if let found, found.id == nil || id != found.id { break }
            // A tool call after its last text: that text is further up.
            guard let said = TranscriptSearch.message(in: object) else { continue }
            if found == nil { found = (id, said) }
            parts.insert(said.text, at: 0)
        }
        guard let found else { return startsMidLine ? .noText : nil }
        return .message(TranscriptSearch.Message(role: .claude, text: parts.joined(separator: "\n\n"), timestamp: found.message.timestamp))
    }

    /// What the main thread's conversation at the end of a transcript waits
    /// on Claude for: its last word, besides harness notes and messages
    /// Claude takes in while a turn runs (attachments).
    enum AwaitedReply: Equatable, Sendable {
        /// A prompt typed at its box that Claude hasn't begun answering: an
        /// Esc gives it back.
        case prompt
        case toolResult
        /// A line of Claude's reply (its first thought counts, an API error
        /// too), or an interrupt: no request waits.
        case none
    }

    /// For the transcript at `path`; nil when its last `tailBytes` hold
    /// none of these.
    static func awaitedReply(path: String, tailBytes: Int = tailBytes) -> AwaitedReply? {
        tail(of: path, bytes: tailBytes).flatMap { awaitedReply(in: $0.data, startsMidLine: $0.startsMidLine) }
    }

    static func awaitedReply(in data: Data, startsMidLine: Bool = false) -> AwaitedReply? {
        for line in lines(of: data, startsMidLine: startsMidLine).reversed() {
            // As JSON writes the interrupt: tool output quoting its words
            // escapes their quotes.
            if line.withUnsafeBytes({ bytes in interruptParts.contains { bytes.containsBytes($0) } }) { return AwaitedReply.none }
            // Tool output, never parsed.
            if line.withUnsafeBytes(TranscriptSearch.isToolResult) { return .toolResult }
            guard let object = line.withUnsafeBytes({ $0.isEmpty ? nil : TranscriptSearch.object($0) }),
                  object["isSidechain"] as? Bool != true
            else { continue }
            if object["type"] as? String == "assistant" { return AwaitedReply.none }
            if object["type"] as? String == "user", TranscriptSearch.message(in: object) != nil { return .prompt }
        }
        return nil
    }

    private static let interruptParts = [
        #""text":"[Request interrupted by user"#, #""content":"[Request interrupted by user"#
    ].map { Array($0.utf8) }

    /// What Claude did at an Esc that stopped its turn.
    enum Interrupt: Equatable {
        case stopped
        /// It went on at once with a message queued in that turn.
        case resumed
    }

    /// How the transcript at `path` shows Claude stopping a turn at an Esc
    /// sent at `date`, nil while it doesn't: its "[Request interrupted by
    /// user" line, which Claude stamps once it read the key (milliseconds,
    /// this Mac's clock). Only what was written past `offset` (the file's
    /// size at the Esc) is read, its last 256 KB at most.
    static func interrupt(path: String, since date: Date, after offset: UInt64, now: Date = Date()) -> Interrupt? {
        guard let tail = tail(of: path, bytes: 256 * 1024, from: offset) else { return nil }
        // Claude stamps milliseconds, cut.
        let sentAt = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded(.down) / 1_000)
        let lines = lines(of: tail.data, startsMidLine: tail.startsMidLine)
        for (index, line) in lines.enumerated().reversed() {
            guard line.withUnsafeBytes({ $0.containsBytes(interruptMarker) }),
                  let object = line.withUnsafeBytes(TranscriptSearch.object), object["type"] as? String == "user",
                  let time = (object["timestamp"] as? String).flatMap(TranscriptSearch.date), time >= sentAt
            else { continue }
            let content = (object["message"] as? [String: Any])?["content"]
            let texts = (content as? String).map { [$0] }
                ?? (content as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            guard texts.contains(where: { $0.hasPrefix("[Request interrupted by user") }) else { continue }
            if lines[index...].contains(where: isQueuedPrompt) { return .resumed }
            return now.timeIntervalSince(time) < resumeDelay ? nil : .stopped
        }
        return nil
    }

    /// The message Claude goes on with is written 1 to 13 ms after the interrupt (2.1.353).
    private static let resumeDelay: TimeInterval = 0.2

    private static func isQueuedPrompt(_ line: Data.SubSequence) -> Bool {
        guard line.withUnsafeBytes({ $0.containsBytes(queuedMarker) }), let object = line.withUnsafeBytes(TranscriptSearch.object) else { return false }
        return object["type"] as? String == "user" && object["promptSource"] as? String == "queued"
    }

    private static let interruptMarker = Array("[Request interrupted by user".utf8)
    private static let queuedMarker = Array(#""promptSource":"queued""#.utf8)

    /// `data`'s lines, the first left out when the window cut it.
    private static func lines(of data: Data, startsMidLine: Bool) -> [Data.SubSequence] {
        var whole: Data.SubSequence = data[...]
        if startsMidLine {
            guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else { return [] }
            whole = data[data.index(after: newline)...]
        }
        return whole.split(separator: UInt8(ascii: "\n"))
    }
}
