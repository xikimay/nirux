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
    /// The pull request the session linked first after the write (Claude
    /// links one after each push), else the only one it linked.
    public let pullRequest: LineMomentSearch.PullRequest?
    /// The turns of the conversation that wrote the line.
    public var turns = 1

    public init(
        messageID: String, time: Date?, quote: String?, quoteIsThinking: Bool,
        pullRequest: LineMomentSearch.PullRequest? = nil, turns: Int = 1
    ) {
        self.messageID = messageID
        self.time = time
        self.quote = quote
        self.quoteIsThinking = quoteIsThinking
        self.pullRequest = pullRequest
        self.turns = turns
    }
}

/// Reads a conversation for the moments that wrote a file's lines. Only the
/// calls that write the file, named by its path, are read: an edit or a
/// write of it, or a command or script whose write goes to it
/// (`destinations`). A line is found where such a call's text holds it whole,
/// blanks and backslashes ignored: one of its lines, or in a command or
/// script, code between quotes too, `\n` escapes ending lines or not. An
/// edit counts when its new text holds the line and its old text didn't; a
/// script's edit call doesn't write the text it keeps or replaces. A call
/// counts once its result says it went through: a failed edit or write wrote
/// nothing, and a failed script, which may have written before it stopped,
/// only counts for a line no other call wrote. The first write is the
/// moment: later writes of the same text (a revert, a mutation check) keep a
/// line, they don't make it.
public struct LineMomentSearch: TranscriptLineParser {
    public struct Target: Equatable, Sendable {
        public let line: Int
        public let text: String
        /// The file's path from the repository's top, as written then.
        public let path: String
        /// When the line was committed: a write after it is another
        /// commit's. Nil for a line not committed yet.
        public let before: Date?

        public init(line: Int, text: String, path: String, before: Date?) {
            self.line = line
            self.text = text
            self.path = path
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
    public static let commitSlack: TimeInterval = 60
    static let writeTools: Set<String> = ["Write", "Edit", "MultiEdit", "NotebookEdit"]
    /// Where a command or a script writes: a redirect or `tee`, a file
    /// opened to write, a write or edit call whose first argument quotes the
    /// path (`root + "/Sources/A.swift"` too), a patch's file.
    // swiftlint:disable:next force_try
    static let destination = try! NSRegularExpression(pattern: [
        #"(?:>>?|\btee(?:\s+-a)?)\s*['"]?([^\s'"|;&<>()]+)"#,
        #"\bopen\(\s*['"]([^'"]+)['"]\s*,\s*['"][wa]"#,
        #"\bPath\(\s*['"]([^'"]+)['"]\s*\)\s*\.write_(?:text|bytes)\("#,
        #"\b(?:writeFileSync|writeFile|appendFileSync|appendFile|edit|write)\(\s*[^,()'"`]{0,80}['"`]([^'"`]+)['"`]"#,
        #"^\*\*\* (?:Update|Add) File:\s*(\S+)"#,
        #"^\+\+\+ b/(\S+)"#
    ].joined(separator: "|"), options: .anchorsMatchLines)
    /// A script that may write through a variable or a template: `edit(f, …)`,
    /// `write(\`\${W}/…\`, …)`, `p.write_text(…)`.
    // swiftlint:disable:next force_try
    static let scriptWrite = try! NSRegularExpression(
        pattern: #"\b(?:edit|write|writeFile|writeFileSync|appendFile|appendFileSync)\(|\.write_(?:text|bytes)\("#
    )
    /// The text a script's edit call keeps or replaces: the first string of
    /// `edit(path, old, new)`, of an `[old, new]` pair, of `.replace(old, …)`.
    // swiftlint:disable:next force_try
    static let anchor = try! NSRegularExpression(pattern: {
        let literal = #"'(?:[^'\\\n]|\\.)*+'|"(?:[^"\\\n]|\\.)*+"|`(?:[^`\\]|\\.)*+`"#
        return #"(?:\bedit\(\s*[^,()]{1,200}+,\s*|\.replace\(\s*)("# + literal + #")\s*,|\[\s*("# + literal + #")\s*,\s*(?:"#
            + literal + #")\s*\]"#
    }())
    /// `sed -i` and `perl -i`: every word up to the end of the command.
    // swiftlint:disable:next force_try
    static let inPlace = try! NSRegularExpression(pattern: #"(?:\bsed\s+(?:-[a-zA-Z]+\s+)*-i|\bperl\s+-[a-z]*i[a-z]*)\b[^\n|;&]*"#)
    /// What ends a line quoted in code.
    static let boundaries: Set<Character> = ["\n", "'", "\"", "`"]

    private let paths: Set<String>
    /// The checkouts' top folders: `root/path` names a file.
    private let roots: [String]
    private let names: [Data]
    private let needles: [(target: Target, needle: String)]
    /// A call's write of a line, where the conversation had got to.
    private struct Hit {
        let line: Int
        let moment: LineMoment
        let turn: Int
        let position: Int
    }

    private var moments: [Int: Hit] = [:]
    /// Lines only failed scripts wrote.
    private var weak: [Int: Hit] = [:]
    /// Calls whose result hasn't come yet, in order.
    private var pending: [(id: String, isScript: Bool, hits: [Hit])] = []
    private var turnsByLine: [Int: Set<Int>] = [:]
    public private(set) var customTitle: String?
    public private(set) var aiTitle: String?
    /// Each pull request the session linked, once, in order.
    public private(set) var pullRequests: [PullRequest] = []
    private var links: [(position: Int, pullRequest: PullRequest)] = []
    private var position = 0
    private var turn = 0
    private var lastWords: (text: String, isThinking: Bool)?

    public var title: String? { customTitle ?? aiTitle }

    /// The lines found, by line number. A call with no result yet (the
    /// conversation stops there) counts like a failed script.
    public var found: [Int: LineMoment] {
        var hits = weak
        let waiting = pending.flatMap(\.hits)
        for hit in waiting where hits[hit.line] == nil { hits[hit.line] = hit }
        hits.merge(moments) { _, done in done }
        return Dictionary(uniqueKeysWithValues: hits.map { line, hit in
            let turns = turnsByLine[line, default: []].union(waiting.filter { $0.line == line }.map(\.turn))
            let moment = hit.moment
            return (line, LineMoment(
                messageID: moment.messageID, time: moment.time, quote: moment.quote, quoteIsThinking: moment.quoteIsThinking,
                pullRequest: links.first { $0.position > hit.position }?.pullRequest ?? (pullRequests.count == 1 ? pullRequests[0] : nil),
                turns: max(1, turns.count)
            ))
        })
    }

    public init() {
        self.init(targets: [], roots: [])
    }

    /// `roots`: the top folders of the repository's checkouts.
    public init(targets: [Target], roots: [String]) {
        paths = Set(targets.map(\.path))
        self.roots = roots
        names = Set(paths.map { ($0 as NSString).lastPathComponent }).sorted().map { Data($0.utf8) }
        needles = targets.compactMap { target in
            let needle = Self.normalized(target.text)
            return needle.count >= Self.minimumLength ? (target, needle) : nil
        }
    }

    /// Without blanks and backslashes.
    public static func normalized(_ text: String) -> String {
        var copy = text
        let ascii: String? = copy.withUTF8 { buf in
            for b in buf where b >= 0x80 { return nil }
            var out: [UInt8] = []
            out.reserveCapacity(buf.count)
            for b in buf {
                if b != 0x5C && !isASCIIWhitespace(b) { out.append(b) }
            }
            return String(decoding: out, as: UTF8.self)
        }
        if let ascii { return ascii }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !$0.properties.isWhitespace && $0 != "\\" })
        return String(scalars)
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// `text` normalized line by line, its lines joined by newlines; with
    /// `escapes`, code quoting lines, whose unescaped `\n` ends one too.
    static func lines(_ text: String, escapes: Bool) -> String {
        var copy = text
        let ascii: String? = copy.withUTF8 { buf in
            for b in buf where b >= 0x80 { return nil }
            var out: [UInt8] = []
            out.reserveCapacity(buf.count)
            var index = 0
            while index < buf.count {
                let b = buf[index]
                index += 1
                if b == 0x0A {
                    out.append(0x0A)
                } else if b == 0x5C {
                    guard escapes, index < buf.count, buf[index] == 0x6E || buf[index] == 0x5C else { continue }
                    if buf[index] == 0x6E { out.append(0x0A) }
                    index += 1
                } else if !isASCIIWhitespace(b) {
                    out.append(b)
                }
            }
            return String(decoding: out, as: UTF8.self)
        }
        if let ascii { return ascii }
        let scalars = Array(text.unicodeScalars)
        var lines = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar == "\n" {
                lines.append("\n")
            } else if scalar == "\\" {
                guard escapes, index < scalars.count, scalars[index] == "n" || scalars[index] == "\\" else { continue }
                if scalars[index] == "n" { lines.append("\n") }
                index += 1
            } else if !scalar.properties.isWhitespace {
                lines.append(scalar)
            }
        }
        return String(lines)
    }

    /// Each normalized line of a file's text.
    static func lineSet(_ text: String) -> Set<Substring> {
        Set(lines(text, escapes: false).split(separator: "\n"))
    }

    /// Where a command or a script writes.
    static func destinations(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        let written = destination.matches(in: text, range: range).compactMap { match in
            (1..<match.numberOfRanges).lazy.compactMap { Range(match.range(at: $0), in: text) }.first.map { String(text[$0]) }
        }
        let edited = inPlace.matches(in: text, range: range).flatMap { match in
            Range(match.range, in: text).map { range in
                text[range].split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: .init(charactersIn: "'\"")) }
            } ?? []
        }
        return written + edited
    }

    /// Whether `text` spells `path` whole: after a checkout's root, or where
    /// a string starts (a quote, `./`, a template's `}/`).
    private func spells(_ text: String, _ path: String) -> Bool {
        var from = text.startIndex
        while let range = text.range(of: path, options: .literal, range: from..<text.endIndex) {
            let before = text[..<range.lowerBound]
            if roots.contains(where: { before.hasSuffix($0 + "/") }) || Self.pathStarts.contains(where: { before.hasSuffix($0) }) {
                return true
            }
            from = text.index(after: range.lowerBound)
        }
        return false
    }

    private static let pathStarts = ["'", "\"", "`"].flatMap { [$0, $0 + "/", $0 + "./"] } + ["}/"]

    /// Whether `name`, a call's file or a write's destination, is `path`.
    private func names(_ name: String, _ path: String) -> Bool {
        name == path || name == "./" + path || name == "/" + path || roots.contains { name == $0 + "/" + path }
    }

    /// Whether `lines` holds `needle` as one of them, or quoted whole.
    static func holds(_ lines: String, _ needle: String) -> Bool {
        var from = lines.startIndex
        while let range = lines.range(of: needle, options: .literal, range: from..<lines.endIndex) {
            let before = range.lowerBound > lines.startIndex ? lines[lines.index(before: range.lowerBound)] : "\n"
            let after = range.upperBound < lines.endIndex ? lines[range.upperBound] : "\n"
            if boundaries.contains(before), boundaries.contains(after) { return true }
            from = lines.index(after: range.lowerBound)
        }
        return false
    }

    private static let assistantKey = Data(#""type":"assistant""#.utf8)
    private static let userKey = Data(#""type":"user""#.utf8)
    private static let toolResultKey = Data(#""type":"tool_result""#.utf8)
    private static let toolUseKey = Data(#""tool_use_id""#.utf8)
    private static let wordKeys = [Data(#""type":"text""#.utf8), Data(#""type":"thinking""#.utf8)]
    private static let metadataKeys = [#""type":"custom-title""#, #""type":"ai-title""#, #""type":"pr-link""#].map { Data($0.utf8) }

    private static let progressPrefix = Data(#"{"type":"progress","#.utf8)
    private static let snapshotPrefix = Data(#"{"type":"file-history-snapshot","#.utf8)

    public mutating func consume(line: Data) {
        position += 1
        if pending.isEmpty && (line.starts(with: Self.progressPrefix) || line.starts(with: Self.snapshotPrefix)) {
            return
        }
        // Most lines are read no further than these keys.
        let isAssistant = line.contains(Self.assistantKey)
        if !pending.isEmpty, !isAssistant, line.contains(Self.toolUseKey) {
            return settle(results: line)
        }
        let isPrompt = !isAssistant && line.contains(Self.userKey) && !line.contains(Self.toolResultKey)
        let isMetadata = !isAssistant && !isPrompt && Self.metadataKeys.contains { line.contains($0) }
        let mayMatter = isPrompt || isMetadata
            || isAssistant && (Self.wordKeys.contains { line.contains($0) } || names.contains { line.contains($0) })
        guard mayMatter, let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["isSidechain"] as? Bool != true
        else { return }
        switch object["type"] as? String {
        case "custom-title": customTitle = object["customTitle"] as? String ?? customTitle
        case "ai-title": aiTitle = object["aiTitle"] as? String ?? aiTitle
        case "pr-link":
            guard let number = object["prNumber"] as? Int else { break }
            let linked = PullRequest(number: number, url: object["prUrl"] as? String)
            links.append((position, linked))
            if !pullRequests.contains(where: { $0.number == number }) { pullRequests.append(linked) }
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

    /// The results of the calls waiting for theirs.
    private mutating func settle(results line: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], object["isSidechain"] as? Bool != true,
              let blocks = (object["message"] as? [String: Any])?["content"] as? [[String: Any]]
        else { return }
        for block in blocks where block["type"] as? String == "tool_result" {
            guard let index = pending.firstIndex(where: { $0.id == block["tool_use_id"] as? String }) else { continue }
            let call = pending.remove(at: index)
            let failed = block["is_error"] as? Bool == true
            if failed && !call.isScript { continue }
            for hit in call.hits {
                turnsByLine[hit.line, default: []].insert(hit.turn)
                if failed {
                    if weak[hit.line] == nil { weak[hit.line] = hit }
                } else if moments[hit.line] == nil {
                    moments[hit.line] = hit
                }
            }
        }
    }

    private static func isPrompt(_ object: [String: Any]) -> Bool {
        guard object["isMeta"] as? Bool != true, let message = object["message"] as? [String: Any] else { return false }
        if message["content"] is String { return true }
        guard let blocks = message["content"] as? [[String: Any]] else { return false }
        return !blocks.contains { $0["type"] as? String == "tool_result" }
    }

    private static let fractionalISO = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private static func parseTimestamp(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        if let secs = ISO8601Timestamp.parse(text) { return Date(timeIntervalSince1970: secs) }
        return try? fractionalISO.parse(text)
    }

    private mutating func read(reply object: [String: Any]) {
        guard let blocks = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return }
        var cachedTime: Date??
        func replyTime() -> Date? {
            if let cachedTime { return cachedTime }
            let parsed = Self.parseTimestamp(object["timestamp"])
            cachedTime = .some(parsed)
            return parsed
        }
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.allSatisfy(\.isWhitespace) { lastWords = (text, false) }
            case "thinking":
                if let text = block["thinking"] as? String, !text.allSatisfy(\.isWhitespace) { lastWords = (text, true) }
            case "tool_use":
                guard let name = block["name"] as? String, let input = block["input"] as? [String: Any] else { continue }
                let hits = look(at: name, input: input, messageID: object["uuid"] as? String ?? "", time: replyTime)
                if !hits.isEmpty { pending.append((block["id"] as? String ?? "", !Self.writeTools.contains(name), hits)) }
            default:
                continue
            }
        }
    }

    private func look(at tool: String, input: [String: Any], messageID: String, time: () -> Date?) -> [Hit] {
        guard !needles.isEmpty else { return [] }
        let named: Set<String>
        let wrote: (String) -> Bool
        if let file = input["file_path"] as? String ?? input["notebook_path"] as? String {
            guard Self.writeTools.contains(tool) else { return [] }
            named = paths.filter { names(file, $0) }
            guard !named.isEmpty else { return [] }
            let (new, old) = Self.texts(tool: tool, input: input)
            let (written, replaced) = (Self.lineSet(new), old.map(Self.lineSet))
            wrote = { written.contains(Substring($0)) && replaced?.contains(Substring($0)) != true }
        } else {
            let (new, _) = Self.texts(tool: tool, input: input)
            let destinations = Self.destinations(in: new)
            let writes = Self.scriptWrite.firstMatch(in: new, range: NSRange(new.startIndex..., in: new)) != nil
            named = paths.filter { path in destinations.contains { names($0, path) } || writes && spells(new, path) }
            guard !named.isEmpty else { return [] }
            // In a quoted string an escaped newline can end a line. In a heredoc it is literal code.
            var texts = [Self.lines(new, escapes: false)]
            if new.utf8.contains(UInt8(ascii: "\\")) { texts.append(Self.lines(new, escapes: true)) }
            let wholeLines = needles.count > 1 ? Set(texts.lazy.flatMap { $0.split(separator: "\n").lazy.map { Data($0.utf8) } }) : []
            let kept = Self.anchors(in: new)
            wrote = { needle in
                guard !kept.contains(Substring(needle)) else { return false }
                return (!wholeLines.isEmpty && wholeLines.contains(Data(needle.utf8))) || texts.contains { Self.holds($0, needle) }
            }
        }
        let resolvedTime = time()
        return needles.compactMap { target, needle in
            guard named.contains(target.path), wrote(needle) else { return nil }
            if let before = target.before, let resolvedTime, resolvedTime > before.addingTimeInterval(Self.commitSlack) { return nil }
            let moment = LineMoment(messageID: messageID, time: resolvedTime, quote: lastWords?.text, quoteIsThinking: lastWords?.isThinking ?? false)
            return Hit(line: target.line, moment: moment, turn: turn, position: position)
        }
    }

    /// The normalized lines of what a script's edit calls keep or replace.
    static func anchors(in text: String) -> Set<Substring> {
        Set(anchor.matches(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { match in
            (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text) }.flatMap { range in
                lines(String(text[range].dropFirst().dropLast()), escapes: true).split(separator: "\n")
            }
        })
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
