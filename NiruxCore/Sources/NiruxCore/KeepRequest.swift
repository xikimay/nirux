import Foundation

/// A message the user sent an agent, as the agent's own transcript has it.
public struct SentMessage: Equatable, Sendable {
    public enum Picture: Equatable, Sendable {
        case data(Data)
        case file(String)
    }

    public var text: String
    public var at: TimeInterval
    /// The last picture it came with.
    public var picture: Picture?
    /// A hook brought it in: no key typed it.
    public var isInjected: Bool

    public init(text: String, at: TimeInterval, picture: Picture? = nil, isInjected: Bool = false) {
        self.text = text
        self.at = at
        self.picture = picture
        self.isInjected = isInjected
    }
}

/// The user's words that ask an agent to keep a fact, looked for in what
/// they last sent it (docs/design/knowledge-bricks.md, "Keep this").
public enum KeepRequest: Equatable, Sendable {
    /// They typed it: the sentence, as they wrote it.
    case typed(quote: String, at: TimeInterval)
    /// They sent it, but nothing shows that they typed it.
    case sent(quote: String, at: TimeInterval)
    /// They wrote it, but it asks for nothing: the fact is the agent's idea.
    case asksNothing(quote: String, at: TimeInterval)
    /// None of the last messages says it.
    case missing

    /// An older message no longer asks for anything.
    public static let reach = 3
    /// How long before its stamp a conversation's first message may have been sent.
    static let firstMessageWindow: TimeInterval = 10

    /// `input`: what reached the agent's terminal; nil when nothing tells.
    /// `corrects`: words that say a fact changed ask for it too.
    /// `stampStep`: how finely the transcript tells time.
    public static func find(
        _ words: String, in messages: [SentMessage], input: TypedInput?, corrects: Bool = false, stampStep: TimeInterval = 0.001
    ) -> KeepRequest {
        for index in messages.indices.reversed().prefix(reach) {
            let message = messages[index]
            guard let (sentence, quotes) = place(of: words, in: message.text), let whole = quotes.first else { continue }
            let asking = quotes.map { (quote: $0, phrases: KeepPhrases.asking($0, in: sentence, corrects: corrects)) }.filter { !$0.phrases.isEmpty }
            guard !asking.isEmpty else { return .asksNothing(quote: whole, at: message.at) }
            let previous = messages[..<index].last { !$0.isInjected }?.at ?? message.at - firstMessageWindow
            let typed = message.isInjected ? nil : asking.first { ask in
                ask.phrases.contains { input?.typed(ask.quote, asking: $0, in: message.text, sentAt: message.at, after: previous, stampStep: stampStep) == true }
            }
            return typed.map { .typed(quote: $0.quote, at: message.at) } ?? .sent(quote: whole, at: message.at)
        }
        return .missing
    }

    /// The sentence of `text` that holds `words`, or all of it when they
    /// run over several; and what a proof can quote, as `text` has it: that
    /// sentence, then the words alone, what follows them being maybe pasted.
    private static func place(of words: String, in text: String) -> (sentence: String, quotes: [String])? {
        let (words, whole) = (KnowledgeText.normalized(words), KnowledgeText.normalized(text))
        func range(in text: String) -> Range<String.Index>? {
            text.range(of: words, options: [.caseInsensitive, .diacriticInsensitive])
        }
        guard let exact = range(in: whole) else { return nil }
        var sentence: String?
        for line in text.components(separatedBy: .newlines).map(KnowledgeText.normalized) where sentence == nil {
            line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { part, _, _, stop in
                guard let part, range(in: part) != nil else { return }
                sentence = part.trimmingCharacters(in: .whitespaces)
                stop = true
            }
        }
        return (sentence ?? whole, [sentence, String(whole[exact])].compactMap(\.self).filter { $0.count <= KnowledgeBrick.maxQuoteLength })
    }
}
