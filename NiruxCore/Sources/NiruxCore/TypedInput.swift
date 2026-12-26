import Foundation

/// What reached a terminal since its shell started, to tell a message typed
/// key by key from one pasted, dictated or typed by Nirux. It holds the texts
/// that came in one piece and, of the keys, only how many came before each
/// Enter: never which. In memory only.
public struct TypedInput: Equatable, Sendable {
    private struct Piece: Equatable, Sendable {
        let text: String
        let at: TimeInterval
    }

    private struct Sent: Equatable, Sendable {
        let at: TimeInterval
        let keys: Int
    }

    static let maxPieceBytes = 4 << 20
    static let maxSent = 200
    /// A dead key and the letter after it can come together, as "'s".
    static let composedLength = 2
    /// A piece this long may come back in a later message: a draft put aside.
    static let recalledLength = 10
    /// A transcript rounds a message's time down, and a key may be noted late.
    static let stampSlack: TimeInterval = 1

    private static let pasteStart = Data("\u{1B}[200~".utf8)
    /// Ghostty writes it apart from the text it ends.
    public static let pasteEnd = Data("\u{1B}[201~".utf8)

    private var pieces: [Piece] = []
    private var sent: [Sent] = []
    private var keys = 0
    private var openPaste: Data?
    /// Nothing is told of a message sent before.
    private var knownSince: TimeInterval

    public init(since: TimeInterval) { knownSince = since }

    /// `sends`: it ends on the Enter that sends the prompt.
    public mutating func note(_ data: Data, sends: Bool, at time: TimeInterval) {
        if let openPaste {
            notePaste(openPaste + data, at: time)
        } else if data.starts(with: Self.pasteStart) {
            notePaste(data.dropFirst(Self.pasteStart.count), at: time)
        } else if data.first != 0x1B {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
            if text.count <= Self.composedLength { keys += text.count } else { keep(text, at: time) }
        }
        guard sends, openPaste == nil else { return }
        sent = (sent + [Sent(at: time, keys: keys)]).suffix(Self.maxSent)
        keys = 0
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

    /// Whether `quote`, words of `message`, was typed key by key: sent from
    /// this terminal at `time`, after the message sent at `previous`, by an
    /// Enter that follows enough keys (half: a completion types the rest),
    /// and no part of it came in one piece.
    public func typed(_ quote: String, in message: String, sentAt time: TimeInterval, after previous: TimeInterval) -> Bool {
        guard time > knownSince, sent.contains(where: {
            $0.at > previous && $0.at <= time + Self.stampSlack && $0.keys * 2 >= quote.count
        }) else { return false }
        func plain(_ text: String) -> String { KnowledgeText.normalized(text).precomposedStringWithCanonicalMapping }
        let whole = plain(message)
        let inPieces = pieces.filter { $0.at > previous || $0.text.count >= Self.recalledLength }
            .flatMap { whole.occurrences(of: plain($0.text)) }
        return whole.occurrences(of: plain(quote)).contains { range in !inPieces.contains { $0.overlaps(range) } }
    }

    /// Whether some text that came in one piece holds `words`, in any case.
    func cameInOnePiece(_ words: String) -> Bool {
        pieces.contains { KeepPhrases.folded($0.text).contains(words) }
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
