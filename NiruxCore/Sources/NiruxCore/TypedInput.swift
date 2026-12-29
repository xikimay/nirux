import Foundation

/// What reached a terminal since its shell started, to tell a message typed
/// key by key from one pasted, dictated or handed over by Nirux. It holds the
/// texts that came in one piece and, of the keys, the line under way; after
/// its Enter, only a fingerprint of each word, which nothing outside this
/// process can read. In memory only.
public struct TypedInput: Equatable, Sendable {
    private struct Piece: Equatable, Sendable {
        let text: String
        let at: TimeInterval
    }

    private struct Sent: Equatable, Sendable {
        let at: TimeInterval
        let words: Set<Int>

        /// How much of `text`, in letters, is words typed before this Enter.
        func share(of text: String) -> Double {
            let all = TypedInput.words(of: text)
            let typed = all.filter { words.contains($0.hashValue) }
            return Double(typed.reduce(0) { $0 + $1.count }) / Double(max(1, all.reduce(0) { $0 + $1.count }))
        }
    }

    static let maxPieceBytes = 4 << 20
    static let maxSent = 200
    /// A dead key and the letter after it can come together, as "'s".
    static let composedLength = 2
    /// A piece this long may come back in a later message: a draft put aside.
    static let recalledLength = 10

    private static let pasteStart = Data("\u{1B}[200~".utf8)
    /// Ghostty writes it apart from the text it ends.
    public static let pasteEnd = Data("\u{1B}[201~".utf8)

    private var pieces: [Piece] = []
    private var sent: [Sent] = []
    private var line = ""
    private var dialogLine = ""
    private var openPaste: Data?
    /// Nothing is told of a message sent before.
    private var knownSince: TimeInterval

    public init(since: TimeInterval) { knownSince = since }

    /// What the next Enter sends, when the user typed all of it key by key;
    /// nil when any of it came in one piece, or may sit elsewhere.
    public var typedLine: String? { openPaste == nil && !line.contains(Self.wordEnd) && !goesOn ? line : nil }

    /// Claude Code: a backslash, then Enter, adds a line to the message.
    private var goesOn: Bool { line.last == "\\" }

    /// `sends`: it ends on the Enter that sends the prompt.
    public mutating func note(_ data: Data, sends: Bool, at time: TimeInterval) {
        let goesOn = goesOn
        if let openPaste {
            notePaste(openPaste + data, at: time)
        } else if data.starts(with: Self.pasteStart) {
            endWord()
            notePaste(data.dropFirst(Self.pasteStart.count), at: time)
        } else {
            noteKeys(data, at: time)
        }
        guard sends, openPaste == nil else { return }
        if goesOn { return }
        sent = (sent + [Sent(at: time, words: Set(Self.words(of: line).map(\.hashValue)))]).suffix(Self.maxSent)
        line = ""
    }

    /// A key that a dialog takes: the line under way stays in the prompt.
    /// Text may go there too, if the dialog closed without telling.
    public mutating func noteInDialog(_ data: Data, sends: Bool, isAnswer: Bool, at time: TimeInterval) {
        swap(&line, &dialogLine)
        note(data, sends: sends, at: time)
        swap(&line, &dialogLine)
        if !isAnswer, data.first != 0x1B { endWord() }
    }

    /// Nirux pressed Enter after a paste of its own: the prompt is empty, and
    /// the user sent nothing.
    public mutating func noteEnterByNirux() { line = "" }

    /// A message Nirux hands the agent without this terminal.
    public mutating func noteDelivered(_ text: String, at time: TimeInterval) { keep(text, at: time) }

    private mutating func noteKeys(_ data: Data, at time: TimeInterval) {
        let text = data.first == 0x1B ? "" : String(decoding: data, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
        if text.count > Self.composedLength {
            endWord()
            keep(text, at: time)
        } else if !text.isEmpty {
            line += text
        } else if data.elementsEqual([0x7F]) || data.elementsEqual([0x08]) {
            if let last = line.last, last != Self.wordEnd { line.removeLast() }
        } else {
            // The cursor may have moved.
            endWord()
        }
    }

    private static let wordEnd: Character = "\n"

    /// The next key starts another word.
    private mutating func endWord() {
        if line.last != Self.wordEnd { line.append(Self.wordEnd) }
    }

    private static func words(of text: String) -> [Substring] {
        KeepPhrases.folded(text).split { !$0.isLetter && !$0.isNumber }
    }

    private mutating func notePaste(_ data: Data, at time: TimeInterval) {
        let end = data.range(of: Self.pasteEnd)
        openPaste = end == nil ? data : nil
        if let end { keep(String(decoding: data[..<end.lowerBound], as: UTF8.self), at: time) }
    }

    private mutating func keep(_ text: String, at time: TimeInterval) {
        guard !text.isEmpty else { return }
        pieces.append(Piece(text: text, at: time))
        while pieces.reduce(0, { $0 + $1.text.utf8.count }) > Self.maxPieceBytes {
            pieces.removeFirst()
            // One too long to hold leaves nothing to compare a message with.
            knownSince = pieces.isEmpty ? .infinity : time
        }
    }

    /// Whether the user typed `quote`, words of `message`, key by key. An
    /// Enter counts only for the message it sent: it came after the one sent
    /// at `previous` and no later than this one, sent at `time`; and before
    /// it came every word of the `phrase` that asks, and half of the quote
    /// (a completion types the rest). No part of it came in one piece. Each
    /// key is noted before the agent can read it, so only the transcript's
    /// rounding, down to its `stampStep`, can put a message before its Enter.
    func typed(
        _ quote: String, asking phrase: KeepPhrases.Phrase, in message: String, sentAt time: TimeInterval, after previous: TimeInterval,
        stampStep: TimeInterval
    ) -> Bool {
        guard time > knownSince, sent.contains(where: {
            $0.at > previous + stampStep && $0.at <= time + stampStep
                && $0.share(of: phrase.text) == 1 && $0.share(of: quote) >= 0.5
        }) else { return false }
        let since = pieces.filter { $0.at > previous }.map { KeepPhrases.folded($0.text) }
        guard !phrase.sides.contains(where: { side in since.contains { $0.contains(side) } }) else { return false }
        func plain(_ text: String) -> String { KnowledgeText.normalized(text).precomposedStringWithCanonicalMapping }
        let whole = plain(message)
        let inPieces = pieces.filter { $0.at > previous || $0.text.count >= Self.recalledLength }
            .flatMap { whole.occurrences(of: plain($0.text)) }
        return whole.occurrences(of: plain(quote)).contains { range in !inPieces.contains { $0.overlaps(range) } }
    }
}

extension String {
    /// Everywhere it holds `part`, letter for letter; nowhere for an empty one.
    public func occurrences(of part: String) -> [Range<String.Index>] {
        guard !part.isEmpty else { return [] }
        var found: [Range<String.Index>] = []
        var from = startIndex
        while let range = range(of: part, options: .literal, range: from..<endIndex) {
            found.append(range)
            from = index(after: range.lowerBound)
        }
        return found
    }
}
