import Foundation

/// The words of a yes, of a no and of a question that asks to merge, without
/// accents or case. A whole message or nothing: a yes with a condition, a typo
/// that isn't a letter held down or an unknown word is left to the user.
enum AgreementPhrases {
    private static let longest = 60
    private static let commandMarks: Set<Character> = ["/", "!", "#", "@"]
    private static let yesMarks = Set(",.;:!¡'’…-()\"👍👌✅".unicodeScalars)

    /// "Don't merge" says no whatever was asked. A yes needs a question that
    /// asks to merge; "stop" needs that no other was.
    static func word(_ message: String, answering question: Agreement.Question) -> Agreement.Word {
        guard message.count <= longest, !message.contains("?"), let first = message.first, !commandMarks.contains(first) else { return .other }
        let words = folded(message).replacingOccurrences(of: "'", with: "").split { !$0.isLetter && !$0.isNumber }.map(heldLetterReleased)
        guard !words.isEmpty, words.allSatisfy(known.contains) else { return .other }
        /// A word of each group, one right after the other.
        func says(_ groups: Set<String>...) -> Bool {
            words.indices.contains { start in
                start + groups.count <= words.count && groups.indices.allSatisfy { groups[$0].contains(words[start + $0]) }
            }
        }
        // "Don't wait, merge it."
        if says(negations, halts) { return .other }
        func at(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        let named = words.indices.filter { merges.contains(words[$0]) }
        // "Don't merge", "merge pas", "stop the merge queue".
        let refused = named.reduce(into: Set<Int>()) { refused, index in
            if negations.contains(at(index - 1)) || negations.contains(at(index + 1)) || refused.contains(index - 1)
                || articles.contains(at(index - 1)) && halts.contains(at(index - 2)) { refused.insert(index) }
        }
        // "Don't merge it, queue it" is no no.
        if !refused.isEmpty || says(halts, gerunds) { return refused.count == named.count ? .no : .other }
        if question == .somethingElse { return .other }
        let isAsked = question != .unknown
        if says(negations) || says(noes) || says(halts) {
            // "No, do it."
            if says(yeses) || says(merges) || says(acts) && !says(negations) { return .other }
            return isAsked || says(halts) ? .no : .other
        }
        return isAsked && (says(yeses) || says(merges) || says(acts)) && message.allSatisfy(fitsYes) ? .yes : .other
    }

    /// Not a contrary emoji. An approving one can carry a skin tone. (No
    /// `CharacterSet`: on some macOS its unions drop emoji.)
    private static func fitsYes(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character.isWhitespace || character.unicodeScalars.first.map(yesMarks.contains) == true
    }

    static func mergesAsked(in question: String) -> [(repository: String?, number: Int)] {
        let text = folded(question).replacingOccurrences(
            of: #"\[([^\]]*)\]\([^)]*\)|[*`]"#, with: "$1", options: .regularExpression
        ).replacingOccurrences(
            of: #"https?://[^/\s]+/([^/\s]+/[^/\s]+)/pull/(\d+)[^\s?,;)]*"#, with: "$1#$2", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.last == "?",
              let match = asking.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let before = Range(match.range(at: 1), in: text), let list = Range(match.range(at: 2), in: text) else { return [] }
        let sentence = text[before].range(of: #"(?s)^.*[.!?]\s+"#, options: .regularExpression)?.upperBound ?? before.lowerBound
        guard text[sentence..<before.upperBound].range(of: opening, options: .regularExpression) != nil,
              text[list.upperBound...].range(of: ending, options: .regularExpression) != nil else { return [] }
        let listed = String(text[list])
        return reference.matches(in: listed, range: NSRange(listed.startIndex..., in: listed)).compactMap { match in
            guard let number = Range(match.range(at: 2), in: listed).flatMap({ Int(listed[$0]) }) else { return nil }
            return (Range(match.range(at: 1), in: listed).map { String(listed[$0]) }, number)
        }
    }

    private static func folded(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// "yesss" is "yes"; "pass" is a word, not "pas".
    private static func heldLetterReleased(_ word: Substring) -> String {
        guard !known.contains(String(word)), let last = word.last else { return String(word) }
        return String(word.reversed().drop { $0 == last }.reversed()) + String(last)
    }

    private static func group(_ words: String) -> Set<String> { Set(words.split(separator: " ").map(String.init)) }

    private static let yeses = group(
        "yes y yep yeah yup ok okay oki okey sure go lgtm approve approved agreed oui ouais ouaip accord daccord si claro vale dale adelante "
            + "ja jawohl klar gerne sim certo"
    )
    private static let merges = group("merge land queue ship fusionne fusionnez fusionner merger mergez fusiona mergea mergen fondi")
    private static let gerunds = group("merging landing queueing queuing shipping merges")
    /// "Do it": a merge only as an answer.
    private static let acts = group("do faccia faz")
    private static let articles = group("the this that all la le el der den das")
    private static let noes = group("no nope nah non nein nao")
    private static let halts = group("stop wait hold cancel attends attendez arrete annule espera para warte halt aspetta fermo")
    private static let negations = group("not dont never pas ne jamais nicht nie nunca")
    private static let fillers = group(
        "please pls pass thanks thank you merci stp svp ahead it them that this all both now then the pr prs pull request requests and yet for me "
            + "vas alors tout tous toutes les la le cest bon et encore bitte danke gracias por favor grazie bene va obrigado"
    )
    private static let known = Set([yeses, merges, gerunds, acts, articles, noes, halts, negations, fillers].joined())

    private static let verbs = "merg(?:e|ing|er|ez|en)|land(?:ing)?|queu(?:e|ing|eing)|ship(?:ping)?|fusionn(?:e|er|es|ez)|fusion(?:ar|e)"
        + "|mesclar|unire"
    private static let links = "the|merge|merge of|train|train with|train for|queue|pull|requests?|prs?|both|these|now|next|la|le|les|file"
        + "|train avec|train pour|de|du|des|ces|el|los|die|den"
    /// No parentheses: they may hold a condition.
    private static let named = #"(?:[\w.-]+/[\w.-]+)?#\d+\b"#
    /// What comes before the verb, then the pull requests right after it.
    private static let asking = compiled(
        #"(?s)^(.*?)\b(?:\#(verbs))\b(?:[\s:,(]+(?:\#(links))\b)*[\s:(]+"#
            + #"(\#(named)(?:(?:\s*[,&+]|\s+(?:and|et|y|und|e|then|puis)\b)+\s*\#(named))*)"#
    )
    private static let reference = compiled(#"([\w.-]+/[\w.-]+)?#(\d+)\b"#)
    /// All that may stand before the verb: words that ask for a go. "Did you",
    /// "If CI passes, shall I" or "Should I check whether merging" ask something else.
    private static let opening = #"^\W*(?:(?:ok|okay|so|and|then|now|great|alors|donc|bon|et)\b[\s,]*)*(?:(?:"# + [
        "(?:shall|should|can|could|may) (?:i|we)", "(?:do you )?want me to", "would you like me to",
        "(?:(?:am i|are we|is it) )?(?:ok|okay|fine|good|clear|cleared|free|ready)(?: for me)? to",
        "(?:est-ce que )?(?:je|on)(?: (?:peux|peut|dois|doit|lance))?", "(?:puis|dois|peux)-je",
        "(?:tu veux|vous voulez|veux-tu|voulez-vous) que je", "(?:ok|d'accord|bon|feu vert|prete?) (?:pour|a)",
        "quieres que", "puedo", "debo", "lo", "listo para", "quer que eu", "posso", "devo", "pronto para", "vuoi che", "pront[oi] a",
        "(?:soll|darf|kann) ich",
    ].joined(separator: "|") + #")\b\s*)?(?:(?:now|just|also|then|go ahead and|start|launch|run|the|la|le)\b\s*)*$"#
    /// All that may stand after the list: "into main now?".
    private static let ending = #"^(?:[\s,]*(?:now|then|next|too|also|please|together|for you|right (?:away|now)|maintenant|tout de suite|aussi"#
        + #"|ensemble|ahora|agora|adesso|jetzt|(?:in|into|onto|on|to|dans|sur|vers|en|na|auf) (?:the |le |la )?"#
        + #"(?:main|master|trunk|develop|production|merge queue|queue|file))\b)*\s*\?$"#

    private static func compiled(_ pattern: String) -> NSRegularExpression {
        // A constant pattern the tests run.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }
}
