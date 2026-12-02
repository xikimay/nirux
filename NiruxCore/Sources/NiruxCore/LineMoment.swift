import Foundation

/// The moment an agent wrote a line of code: the reply whose tool call wrote
/// it, and the agent's own last words before it in that turn. A quote, never
/// a summary.
public struct LineMoment: Equatable, Sendable {
    /// The reply that wrote the line: where a copy of the conversation can
    /// stop to answer as of then.
    public let messageID: String
    public let time: Date?
    /// What the agent last said or thought in its turn before writing; nil
    /// when it wrote without a word.
    public let quote: String?
    public let quoteIsThinking: Bool
    /// The pull request the session last linked before the write.
    public let pullRequest: LineMomentSearch.PullRequest?
    /// Whether its call wrote the line (an edit, a write) rather than
    /// holding it otherwise (a script, a command).
    public var wrote = true
    /// The turns of the conversation that wrote the line.
    public var turns = 1

    public init(
        messageID: String, time: Date?, quote: String?, quoteIsThinking: Bool,
        pullRequest: LineMomentSearch.PullRequest? = nil, wrote: Bool = true, turns: Int = 1
    ) {
        self.messageID = messageID
        self.time = time
        self.quote = quote
        self.quoteIsThinking = quoteIsThinking
        self.pullRequest = pullRequest
        self.wrote = wrote
        self.turns = turns
    }
}

/// Reads a conversation for the moments that wrote a file's lines. Only the
/// tool calls that name the file are read; a line is found where a call's
/// text holds it, blanks and backslashes ignored (scripts quote code with
/// escapes). An edit counts when its new text holds the line and its old
/// text didn't. A call that writes wins over one that only mentions the
/// line, then the first: later writes of the same text (a mutation check,
/// a revert) keep a line, they don't make it.
public struct LineMomentSearch: TranscriptLineParser {
    public struct Target: Equatable, Sendable {
        public let line: Int
        public let text: String
        /// When the line was committed: a write after it is another
        /// commit's. Nil for a line not committed yet.
        public let before: Date?

        public init(line: Int, text: String, before: Date?) {
            self.line = line
            self.text = text
            self.before = before
        }
    }

    public struct PullRequest: Equatable, Sendable {
        public let number: Int
        public let url: String?

        public init(number: Int, url: String?) {
            self.number = number
            self.url = url
        }
    }

    /// Shorter lines (a brace, `return nil`) are written too often to tell
    /// which write was theirs.
    public static let minimumLength = 12
    /// Clocks of one Mac: a write logged just after the commit is its own.
    static let commitSlack: TimeInterval = 60
    static let writeTools: Set<String> = ["Write", "Edit", "MultiEdit", "NotebookEdit"]
    // swiftlint:disable:next force_try
    static let writeMarker = try! NSRegularExpression(pattern: [
        #"open\([^)]{0,200}['"][wa]['"]"#, #"\.write\("#, "write_text", "writeFile", #"cat\s{0,4}>"#, #"\btee\b"#, "sed -i",
        "perl -[a-z]{0,4}i", "apply_patch", "git apply", #"\bedit\("#, #"\bwrite\("#, "Begin Patch"
    ].joined(separator: "|"))

    public let fileName: String
    private let fileNameBytes: Data
    private let needles: [(target: Target, needle: String)]
    private var best: [Int: (moment: LineMoment, writes: Bool)] = [:]
    private var turnsByLine: [Int: (writes: Set<Int>, mentions: Set<Int>)] = [:]
    public private(set) var customTitle: String?
    public private(set) var aiTitle: String?
    public private(set) var pullRequest: PullRequest?
    private var turn = 0
    private var lastWords: (text: String, isThinking: Bool)?

    public var title: String? { customTitle ?? aiTitle }

    /// The lines found, by line number.
    public var found: [Int: LineMoment] {
        Dictionary(uniqueKeysWithValues: best.map { line, entry in
            var moment = entry.moment
            moment.wrote = entry.writes
            let turns = turnsByLine[line]
            moment.turns = max(1, entry.writes ? turns?.writes.count ?? 0 : turns?.mentions.count ?? 0)
            return (line, moment)
        })
    }

    public init() {
        self.init(fileName: "", targets: [])
    }

    public init(fileName: String, targets: [Target]) {
        self.fileName = fileName
        fileNameBytes = Data(fileName.utf8)
        needles = fileName.isEmpty ? [] : targets.compactMap { target in
            let needle = Self.normalized(target.text)
            return needle.count >= Self.minimumLength ? (target, needle) : nil
        }
    }

    public static func normalized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !$0.properties.isWhitespace && $0 != "\\" })
        return String(scalars)
    }

    private static let assistantKey = Data(#""type":"assistant""#.utf8)
    private static let userKey = Data(#""type":"user""#.utf8)
    private static let toolResultKey = Data(#""type":"tool_result""#.utf8)
    private static let wordKeys = [Data(#""type":"text""#.utf8), Data(#""type":"thinking""#.utf8)]
    private static let metadataKeys = [#""type":"custom-title""#, #""type":"ai-title""#, #""type":"pr-link""#].map { Data($0.utf8) }

    public mutating func consume(line: Data) {
        // Most lines are read no further than these keys.
        let isAssistant = line.range(of: Self.assistantKey) != nil
        let isPrompt = !isAssistant && line.range(of: Self.userKey) != nil && line.range(of: Self.toolResultKey) == nil
        let isMetadata = !isAssistant && !isPrompt && Self.metadataKeys.contains { line.range(of: $0) != nil }
        let mayMatter = isPrompt || isMetadata
            || isAssistant && (Self.wordKeys.contains { line.range(of: $0) != nil } || line.range(of: fileNameBytes) != nil)
        guard mayMatter, let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["isSidechain"] as? Bool != true
        else { return }
        switch object["type"] as? String {
        case "custom-title": customTitle = object["customTitle"] as? String ?? customTitle
        case "ai-title": aiTitle = object["aiTitle"] as? String ?? aiTitle
        case "pr-link":
            if let number = object["prNumber"] as? Int { pullRequest = PullRequest(number: number, url: object["prUrl"] as? String) }
        case "user":
            if Self.isPrompt(object) {
                turn += 1
                lastWords = nil
            }
        case "assistant":
            read(reply: object)
        default:
            break
        }
    }

    private static func isPrompt(_ object: [String: Any]) -> Bool {
        guard object["isMeta"] as? Bool != true, let message = object["message"] as? [String: Any] else { return false }
        if message["content"] is String { return true }
        guard let blocks = message["content"] as? [[String: Any]] else { return false }
        return !blocks.contains { $0["type"] as? String == "tool_result" }
    }

    private mutating func read(reply object: [String: Any]) {
        guard let blocks = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return }
        let time = (object["timestamp"] as? String).flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0) }
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.allSatisfy(\.isWhitespace) { lastWords = (text, false) }
            case "thinking":
                if let text = block["thinking"] as? String, !text.allSatisfy(\.isWhitespace) { lastWords = (text, true) }
            case "tool_use":
                guard let name = block["name"] as? String, let input = block["input"] as? [String: Any] else { continue }
                look(at: name, input: input, messageID: object["uuid"] as? String ?? "", time: time)
            default:
                continue
            }
        }
    }

    private mutating func look(at tool: String, input: [String: Any], messageID: String, time: Date?) {
        let (new, old) = Self.texts(tool: tool, input: input)
        let raw = new + "\n" + (old ?? "")
        guard !needles.isEmpty, raw.contains(fileName) || (input["file_path"] as? String)?.hasSuffix(fileName) == true else { return }
        let written = Self.normalized(new)
        let replaced = old.map(Self.normalized)
        let writes = Self.writeTools.contains(tool)
            || Self.writeMarker.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil
        for (target, needle) in needles where written.contains(needle) && replaced?.contains(needle) != true {
            if let before = target.before, let time, time > before.addingTimeInterval(Self.commitSlack) { continue }
            var turns = turnsByLine[target.line] ?? ([], [])
            if writes { turns.writes.insert(turn) } else { turns.mentions.insert(turn) }
            turnsByLine[target.line] = turns
            if let kept = best[target.line], kept.writes || !writes { continue }
            best[target.line] = (
                LineMoment(
                    messageID: messageID, time: time, quote: lastWords?.text, quoteIsThinking: lastWords?.isThinking ?? false,
                    pullRequest: pullRequest
                ),
                writes
            )
        }
    }

    /// The text a call writes, and for an edit the text it replaces; every
    /// string of any other call's input.
    private static func texts(tool: String, input: [String: Any]) -> (new: String, old: String?) {
        switch tool {
        case "Edit":
            return (input["new_string"] as? String ?? "", input["old_string"] as? String ?? "")
        case "MultiEdit":
            let edits = input["edits"] as? [[String: Any]] ?? []
            return (
                edits.compactMap { $0["new_string"] as? String }.joined(separator: "\n"),
                edits.compactMap { $0["old_string"] as? String }.joined(separator: "\n")
            )
        default:
            return (strings(in: input).joined(separator: "\n"), nil)
        }
    }

    private static func strings(in value: Any) -> [String] {
        switch value {
        case let text as String: [text]
        case let array as [Any]: array.flatMap(strings(in:))
        case let object as [String: Any]: object.keys.sorted().flatMap { strings(in: object[$0] as Any) }
        default: []
        }
    }
}
