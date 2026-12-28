import Foundation

/// The words of a yes, of a no and of a question that asks to merge, without
/// accents or case. A whole message or nothing: a yes with a condition, a typo
/// that isn't a letter held down or an unknown word is left to the user.
enum AgreementPhrases {
    private static let longest = 60

    /// `answersMerge`: it answers a question that asks to merge. Without one a
    /// yes says nothing, and only a stop says no.
    static func word(_ message: String, answersMerge: Bool) -> Agreement.Word {
        guard message.count <= longest, !message.contains("?") else { return .other }
        let words = folded(message).replacingOccurrences(of: "'", with: "").split { !$0.isLetter && !$0.isNumber }.map(squeezed)
        guard !words.isEmpty, words.allSatisfy(known.contains) else { return .other }
        func says(_ group: Set<String>) -> Bool { !group.isDisjoint(with: words) }
        if says(negations) { return says(yeses) || says(halts) || !(answersMerge || says(merges)) ? .other : .no }
        if says(noes) || says(halts) { return says(yeses) || says(merges) || !(answersMerge || says(halts)) ? .other : .no }
        return answersMerge && (says(yeses) || says(merges)) ? .yes : .other
    }

    static func mergesAsked(in question: String) -> [(repository: String?, number: Int)] {
        let text = folded(question).replacingOccurrences(
            of: #"https?://[^/\s]+/([^/\s]+/[^/\s]+)/pull/(\d+)[^\s?,;)]*"#, with: "$1#$2", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.last == "?",
              let match = asking.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let before = Range(match.range(at: 1), in: text), let list = Range(match.range(at: 2), in: text),
              text[before].range(of: notNow, options: .regularExpression) == nil,
              text[list.upperBound...].range(of: anotherObject, options: .regularExpression) == nil else { return [] }
        let listed = String(text[list])
        return reference.matches(in: listed, range: NSRange(listed.startIndex..., in: listed)).compactMap { match in
            guard let number = Range(match.range(at: 2), in: listed).flatMap({ Int(listed[$0]) }) else { return nil }
            return (Range(match.range(at: 1), in: listed).map { String(listed[$0]) }, number)
        }
    }

    private static func folded(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// "yesss" is "yes".
    private static func squeezed(_ word: some StringProtocol) -> String {
        word.reduce(into: "") { if $0.last != $1 { $0.append($1) } }
    }

    private static func group(_ words: String) -> Set<String> { Set(words.split(separator: " ").map(squeezed)) }

    private static let yeses = group(
        "yes y yep yeah yup ok okay oki okey sure go lgtm approve approved agreed oui ouais ouaip accord daccord si claro vale dale adelante "
            + "ja jawohl klar gerne sim certo"
    )
    private static let merges = group("merge land queue ship do fusionne fusionnez fusionner merger mergez fusiona mergea mergen fondi faccia faz")
    private static let noes = group("no nope nah non nein nao")
    private static let halts = group("stop wait hold cancel attends attendez arrete annule espera para warte halt aspetta fermo")
    private static let negations = group("not dont never pas ne jamais nicht nie nunca")
    private static let fillers = group(
        "please pls thanks thank you merci stp svp ahead it them that this all both now then the pr prs pull request requests and yet for me "
            + "vas alors tout tous toutes les la le cest bon et encore bitte danke gracias por favor grazie bene va obrigado"
    )
    private static let known = yeses.union(merges).union(noes).union(halts).union(negations).union(fillers)

    private static let verbs = "merg(?:e|ing|er|ez|en)|land(?:ing)?|queu(?:e|ing|eing)|ship(?:ping)?|fusionn(?:e|er|es|ez)|fusionar|mesclar|unire"
    private static let links = "the|merge|train|queue|pull|requests?|prs?|both|these|now|next|with|for|la|le|les|file|de|du|des|fusion|avec|pour"
        + "|ces|el|los|die|den"
    private static let named = #"(?:[\w.-]+/[\w.-]+)?#\d+\b(?:\s*\([^)]*\))?"#
    /// What comes before the verb, then the pull requests right after it.
    private static let asking = compiled(
        #"^(.*?)\b(?:\#(verbs))\b(?:[\s:,(]+(?:\#(links))\b)*[\s:(]+"#
            + #"(\#(named)(?:(?:\s*[,&+]|\s+(?:and|et|y|und|e|then|puis)\b)+\s*\#(named))*)"#
    )
    private static let reference = compiled(#"([\w.-]+/[\w.-]+)?#(\d+)\b"#)
    /// "Should I wait before merging #12?" asks for something else.
    private static let notNow = #"\b(not|never|without|avoid|stop|hold|wait|skip|cancel|instead|before|after|once|ne|pas|sans|avant|apres"#
        + #"|arrete\w*|attend\w*|evite\w*|no|nicht|non|nao)\b|n't\b"#
    /// "#12's fix", "#12 into my branch".
    private static let anotherObject = #"^(\s*'|\s+(in|into|onto|on|to|with|dans|sur|avec|en)\s+(the |le |la )?"#
        + #"(?!(main|master|trunk|develop|production)\b))"#

    private static func compiled(_ pattern: String) -> NSRegularExpression {
        // A constant pattern the tests run.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }
}
