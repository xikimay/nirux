import Foundation

/// "Full autonomy" in a message: in one part of a sentence, a word for "full" beside one for "autonomy", each in any of six
/// languages, typing mistakes included, whatever stands around. The card it opens gives nothing: one too many costs a click,
/// one missed a night. A question, a quote, a command, a negation before it or a part that keeps a merge back opens none.
enum AutonomyPhrases {
    static func areSaid(in message: String) -> Bool {
        guard let first = message.first, !notWords.contains(first) else { return false }
        let clauses = sentences(of: message).filter { $0.last != "?" }.flatMap(clauses)
        guard let given = clauses.firstIndex(where: gives) else { return false }
        let parts = clauses.enumerated().flatMap { $0.offset == given ? pieces(of: $0.element, at: links) : [$0.element] }
        return !parts.contains { matches(aboutMerges, $0) && matches(keeping, $0) } && !clauses[given...].contains { matches(takenBack, $0) }
    }

    private static func gives(_ clause: String) -> Bool {
        !matches(asking, clause) && pieces(of: clause, at: links).contains { piece in
            let words = piece.split(separator: " ")
            return zip(words, words.dropFirst()).enumerated().contains { index, pair in
                (isFull(pair.0) && isAutonomy(pair.1) || isAutonomy(pair.0) && isFull(pair.1))
                    && !matches(negated, words[..<index].joined(separator: " "))
            }
        }
    }

    /// Another short word is a word of its own: "today" isn't "toda", nor "ville" "volle".
    private static func isFull(_ word: Substring) -> Bool {
        full.contains { isTyped(word, for: $0[...], mistakes: $0 == "full" || $0.count > 5 ? 1 : 0) }
    }

    private static func isAutonomy(_ word: Substring) -> Bool { autonomy.contains { isTyped(word, for: $0[...], mistakes: 2) } }

    /// A mistake: a letter too many, one missing, one for another, or two swapped.
    private static func isTyped(_ typed: Substring, for word: Substring, mistakes: Int) -> Bool {
        if typed.first == word.first { return typed.isEmpty || isTyped(typed.dropFirst(), for: word.dropFirst(), mistakes: mistakes) }
        guard mistakes > 0 else { return false }
        return isTyped(typed.dropFirst(), for: word, mistakes: mistakes - 1)
            || isTyped(typed, for: word.dropFirst(), mistakes: mistakes - 1)
            || isTyped(typed.dropFirst(), for: word.dropFirst(), mistakes: mistakes - 1)
            || typed.prefix(2).elementsEqual(word.prefix(2).reversed())
            && isTyped(typed.dropFirst(2), for: word.dropFirst(2), mistakes: mistakes - 1)
    }

    private static func sentences(of message: String) -> [String] {
        let folded = message.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(
                of: #"\b(all|everything|anything) but (?=for |#|th(?:e|at|is|ose)\b)"#, with: "$1 except ", options: .regularExpression
            )
        let text = [quotes, unasked].reduce(folded) {
            $1.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: " ")
        }
        var sentences = [""]
        for character in text {
            let mark = TurnProse.endsWithQuestionMark(String(character)) ? "?" : character
            sentences[sentences.count - 1].append(mark)
            if ".!?…\n".contains(mark) { sentences.append("") }
        }
        return sentences
    }

    private static func clauses(of sentence: String) -> [String] {
        pieces(of: sentence, at: separator).map { clause in
            clause.replacingOccurrences(of: #"\b([djlmn])'"#, with: "$1 ", options: .regularExpression).replacingOccurrences(of: "'", with: "")
                .split { !$0.isLetter && !$0.isNumber && $0 != "#" }.joined(separator: " ")
        }
    }

    private static func pieces(of text: String, at pattern: NSRegularExpression) -> [String] {
        pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "\n")
            .split(separator: "\n").map(String.init)
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// A command, a mention or a quote.
    private static let notWords: Set<Character> = ["/", "!", "#", "@", ">"]
    private static let quotes = compiled(#""[^"]*"|“[^”]*”|„[^“”]*[“”]|«[^»]*»|`[^`]*`|(?<!\w)'[^']*'(?!\w)"#)
    /// "Without asking me", "don't wait for me" keep nothing back.
    private static let unasked = compiled(#"\b(?:"# + [
        "(?:without|don't|dont|do not|never|no need to) (?:me|my (?:ok|go|approval)|ask(?:ing)?|wait(?:ing)?|stop(?:ping)?)"
            + "(?: for)?(?: me| my (?:ok|go|approval))?(?: first| before)?",
        "sans (?:moi|(?:me |m')?(?:demander|attendre|arreter)|mon (?:ok|accord)|validation)", "n'attends pas", "ne m'attends pas",
        "(?:ne )?(?:me )?demande (?:pas|rien)(?: avant)?", "ne t'arretes? pas",
        "sin (?:mi|preguntar(?:me)?|esperar(?:me)?)", "no (?:me )?(?:preguntes|esperes)", "no pares",
        "ohne (?:mich|zu fragen|mich zu fragen|ruckfragen?)", "(?:frag|warte)(?: mich| auf mich)? nicht",
        "senza (?:di me|chieder(?:e|mi)|aspettar(?:e|mi))", "non (?:chieder(?:e|mi)|aspettar(?:e|mi)|fermarti)",
        "sem (?:mim|(?:me )?perguntar|(?:me )?esperar)", "nao (?:me )?(?:pergunte|espere)", "nao pare",
    ].joined(separator: "|") + #")\b"#)
    private static let separator = compiled(#"\s-+\s|[,;:()–—]|\b(?:and|but|then|et|mais|puis|y|pero|und|aber|ma|mas)\b"#)

    /// Those a letter away too: "fully", "total", "entire", "absolue", "vollen".
    private static let full = [
        "full", "complete", "completely", "totale", "totally", "entirely", "absolute",
        "pleine", "entiere", "toute", "completement", "totalement", "entierement", "pleinement",
        "plena", "piena", "toda", "assoluta", "completamente", "totalmente", "plenamente",
        "voll", "volle", "voller", "vollig", "vollstandige", "komplette",
    ]
    /// "autonome", "autonomo" and "autonom" are near enough.
    private static let autonomy = ["autonomy", "autonomie", "autonomia", "autonomous", "autonomously"]

    /// Where the words' own part of a sentence ends: "I'm not here tonight so you have full autonomy" refuses nothing, nor
    /// does "full autonomy to merge while I'm not here".
    private static let links = compiled(#"\b(?:so|because|since|while|if|when|donc|alors|car|parce que|si|quand|tant que|pendant que"#
        + #"|asi que|entonces|porque|mientras|cuando|also|weil|wenn|solange|wahrend|denn|quindi|perche|se|mentre|quando|entao|enquanto)\b"#
        + #"|\b(?=(?:i|im|ill|ive|je|jsuis|ich|yo|io|eu)\b)"#)
    /// Before the words, a negation of theirs: not that of "not here", "non-stop" or "pas à pas".
    private static let negated = compiled(#"\b(?:(?:not|nicht|cannot|(?:do|does|is|are|ca|wo|should|would|could|must|need|ai)nt)"#
        + #"(?! (?:be )?(?:here|around|home|done|finished|ready|da|fertig)\b)|(?:have|did)nt (?:giv\w+|got|get|sa(?:y|id))|never|nothing"#
        + #"|(?<!\ba )pas(?! (?:a pas|la|dispo|fini\w*|fait\w*|prete?s?|de (?:soucis?|problemes?))\b)|jamais|rien|aucune?|nie|niemals|nichts|kein\w*"#
        + #"|nunca|jamas|nada|niente|nao|no (?:te|tienes|estas|quiero|trabaj\w*|hay|puedes)|non (?:ti|hai|sei|voglio|lavor\w*|puoi))\b"#
        + #"|\b(?:no|non|without|sans|sin|ohne|senza|sem)(?: (?:any|the|need for|giving you|l|la|in|en|con))?$"#)
    /// A question typed without its mark.
    private static let asking = compiled("^(?:what (?:is|does)|whats|why|how (?:is|do|does)|is|does|are (?:you|we)|do (?:you|we)|should (?:i|we)"
        + "|pourquoi|quest ce|cest quoi|est ce|es tu|as tu)\\b")

    private static let takenBack = compiled("^(?:no|nope|nah|not (?:yet|now|today|tonight)|never ?mind|non(?: merci)?|pas (?:encore|maintenant|ce soir)"
        + "|todavia no|aun no|nein(?: danke)?|noch nicht|nicht jetzt|non ancora|nao|ainda nao)$")
    private static let aboutMerges = compiled(#"#\d|\b(?:merg\w*|land(?:ing)?|queue|ship|prs?|pull requests?|fus[io]\w*|mergen|gemergt|mescl\w*)\b"#)
    private static let keeping = compiled(#"\b(?:"# + [
        "not|dont|never|no|nothing|none|without|cant|cannot|wont|shouldnt|stop|(?<!\\b(?:what|(?:everything|all) that) )waits?|hold|leave|ask me|myself|ill"
            + "|except|unless|apart from",
        "pas|jamais|rien|aucune?|sans|arrete|attends|laisse|demande|moi meme|sauf|hormis|excepte",
        "nada|ningun[ao]?|nunca|jamas|sin|espera|deja|preguntame|salvo|excepto|menos",
        "nicht|nie|nichts|keine?n?|ohne|warte|lass|frag|ausser",
        "non|niente|nessun[ao]?|mai|senza|aspetta|lascia|chiedi|tranne|eccetto", "nao|nenhuma?|sem|espere|deix[ea]|pergunte|exceto",
    ].joined(separator: "|") + #")\b"#)

    private static func compiled(_ pattern: String) -> NSRegularExpression {
        // A constant pattern the tests run.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }
}
