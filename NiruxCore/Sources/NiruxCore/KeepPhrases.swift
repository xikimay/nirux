import Foundation

/// The phrases that ask to keep a fact, without accents or case, in English,
/// French, Spanish, German, Italian and Portuguese: in another language the
/// user validates. Whole phrases: "fix the store page" asks to keep nothing.
enum KeepPhrases {
    /// How much around a phrase tells where it came from.
    private static let contextLength = 8

    /// One found in a sentence, and with the few letters before it, then
    /// after: a paste edited in one place still holds the others.
    struct Phrase {
        let text: String
        let sides: [String]
    }

    /// The phrases of `words` that ask, read in their `sentence`: "keep
    /// this" doesn't in "don't keep this". `corrects`: that a fact changed
    /// asks for it too.
    static func asking(_ words: String, in sentence: String, corrects: Bool) -> [Phrase] {
        let text = folded(sentence)
        guard let part = text.range(of: folded(words)) else { return [] }
        return (keeping + (corrects ? changing : [])).flatMap { matches(of: $0, in: text) }.compactMap { phrase in
            guard part.lowerBound <= phrase.lowerBound, phrase.upperBound <= part.upperBound, !isRefused(phrase, in: text) else { return nil }
            let start = text.index(phrase.lowerBound, offsetBy: -contextLength, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(phrase.upperBound, offsetBy: contextLength, limitedBy: text.endIndex) ?? text.endIndex
            let sides = [start..<phrase.upperBound, phrase.lowerBound..<end].filter { $0 != phrase }
            return Phrase(text: String(text[phrase]), sides: (sides.isEmpty ? [phrase] : sides).map { String(text[$0]) })
        }
    }

    /// Whether `text` says that something changed, or isn't so.
    static func denies(_ text: String) -> Bool {
        let text = folded(text)
        return (changing + denying).contains { !matches(of: $0, in: text).isEmpty }
    }

    static func folded(_ text: String) -> String {
        KnowledgeText.normalized(text).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func isRefused(_ phrase: Range<String.Index>, in text: String) -> Bool {
        text[..<phrase.lowerBound].range(of: refusingBefore, options: .regularExpression) != nil
            || text[phrase.upperBound...].range(of: refusingAfter, options: .regularExpression) != nil
    }

    private static func matches(of phrase: NSRegularExpression, in text: String) -> [Range<String.Index>] {
        phrase.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    private static func compiled(_ patterns: [String]) -> [NSRegularExpression] { patterns.compactMap { try? NSRegularExpression(pattern: $0) } }

    private static let this = "(this|that|it|the fact|ca|cela|ceci|que|le fait|esto|eso|das|dass|dies|diese[ns]?|questo|quello|che|isto|isso)"
    private static let keep = "(keep|save|store|record|note|write down|gard(e|er|ez|ons)|conserv(e|er|ez)|enregistre[rz]?|sauvegarde[rz]?|note[rz]?"
        + "|guard[ae]r?|anot[ae]r?|conserva(r|re)?|registra(r|re)?|behalten?|speichern?|speichere|notieren?|salva(re)?|annota(re)?)"

    private static let keeping = compiled([
        #"(?<!\b(do|did|if|as|when|what|where|how) you )(?<!\b(i|we|they)( still| only| vaguely|'ll|'d)? )\bremember\b"#, #"\bmemori[sz]\w*"#, #"\b(don't|do not|never) forget\b"#,
        #"\bret(iens|enez|enir|enons)\b"#, #"\bsouviens[- ]toi\b"#, #"\bsouvenez[- ]vous\b"#, #"\brappelle[- ]toi\b"#,
        #"\b(n')?oublie[sz]? (pas|jamais)\b"#,
        #"\brecuerd(a|e|en)(lo)?\b"#, #"\bno (te |lo )?olvid(es|e|en)\b"#,
        #"\bmerk(e|en)?\b"#, #"\bvergiss\b.{0,30}\bnicht\b"#,
        #"\bricorda(ti|te|lo)?\b"#, #"\bnon (ti )?dimentica(re|rti|rlo|te)\b"#,
        #"\blembr(a|e|ar)\b"#, #"\bnao (te |se )?esque(ca|cas|cer)\b"#,
        #"\b"# + keep + #"(-(le|la|les|moi))?( (bien|aussi|juste|also|too|please|down|aqui|hier|dir|mir|anche|tambien|tambem)){0,2} "# + this + #"\b"#,
        #"\b"# + keep + #"-(le|la|les)\b"#, #"\b(guarda|anota|salva|annota)lo\b"#,
        #"\b"# + keep + #"\b((?!\b(not|never|pas|jamais|nicht|nie|no|non|nao)\b).){0,60}\b(in mind|in memory|en memoire|en tete|en mente|im kopf|a mente|em mente)\b"#,
        #"\bknowledge( base)?(?=\W*$|\W*[.,;:!?])"#, #"\b(dans|a) (la |les )?(base de )?connaissances?\b"#
    ])
    private static let changing = compiled([
        #"\b(changed|no longer|not anymore|(is|are|it's|they're) now|now (is|are|it's|they're|it is|they are)|(was|were|is|are|that's) wrong)\b"#,
        #"\b(a|ont) change\b"#, #"\b(n'est|ne sont|n'a|n'ont) plus\b"#, #"\b(est|sont|c'est) (maintenant|desormais|fausse?s?|faux)\b"#,
        #"\b(maintenant|desormais),? (c'est|ce sont|il|elle|ils|elles|le|la|les)\b"#,
        #"\b(ha|han) cambiado\b"#, #"\bahora (es|son)\b"#, #"\bya no (es|son)\b"#,
        #"\b(hat|haben) sich geandert\b"#, #"\b(ist|sind) (jetzt|nicht mehr)\b"#,
        #"\b(e|sono) cambiat[aoie]\b"#, #"\b(adesso|ora) (e|sono)\b"#, #"\bnon (e|sono) piu\b"#,
        #"\b(mudou|mudaram)\b"#, #"\bagora (e|sao)\b"#, #"\bnao (e|sao) mais\b"#
    ])
    private static let denying = compiled([#"\b(not|never|pas|plus|jamais|nicht|nie|nunca|nao|wrong|faux|fausse|falsch|falso)\b|n't\b"#])
    private static let refusingBefore = #"(\b((\w+n't|not|cannot|dont|never)( ((need|have) )?to)?|no need to|ne|pas|jamais|no|non|nao|nicht|nie) |\bn'|\b(pas besoin|pas la peine|inutile|arretez?|evitez?) d(e |'))"#
        + #"(le |la |les |l'|te |ti |lo |me |se )?$"#
    private static let refusingAfter = #"^( surtout)? pas\b|^((?!\bdass\b)[^.,:;!?–—]){0,30}\bnicht\b"#
}
