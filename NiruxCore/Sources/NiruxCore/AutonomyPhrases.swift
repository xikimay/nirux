import Foundation

/// "Full autonomy", without accents or case, in English, French, Spanish, German, Italian and Portuguese, alone or in a
/// longer message ("full autonomy tonight, I'm off to bed"). In its part of a sentence, nothing stands before it but words
/// that give it, nor after it but until when or why; and no part keeps a merge back ("but don't merge").
enum AutonomyPhrases {
    static func areSaid(in message: String) -> Bool {
        guard let first = message.first, !notWords.contains(first) else { return false }
        let clauses = sentences(of: message).filter { $0.last != "?" }.flatMap(clauses)
        guard let given = clauses.firstIndex(where: { matches(giving, $0) }) else { return false }
        return !clauses.contains { matches(aboutMerges, $0) && matches(keeping, $0) } && !clauses[given...].contains { matches(takenBack, $0) }
    }

    private static func sentences(of message: String) -> [String] {
        let folded = message.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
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
        separator.stringByReplacingMatches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence), withTemplate: "\n")
            .split(separator: "\n").map { clause in
                clause.replacingOccurrences(of: #"\b([djlmn])'"#, with: "$1 ", options: .regularExpression).replacingOccurrences(of: "'", with: "")
                    .split { !$0.isLetter && !$0.isNumber && $0 != "#" }.joined(separator: " ")
            }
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

    /// After a verb: "arbeite nicht in voller Autonomie", but not "avance pas à pas en autonomie totale".
    private static let negated = "not|never|nothing|dont|cant|cannot|wont|(?<!\\ba )pas(?! a pas)|jamais|rien|aucune?|nicht|nie|niemals|nichts|kein\\w*"
        + "|nunca|jamas|nada|niente"
    private static let giving = compiled("^(?!.*\\b(?:\(negated))\\b.*\\b(?:\(phrases))\\b)(?:(?:\(openers)) )*(?:(?:\(before)) )?(?:(?:\(asides)) )*(?:\(phrases))(?: mode)?(?: (?:\(after))(?: .*)?)?$")

    private static let openers = "ok|okay|yes|yep|great|good|perfect|alright|right|so|now|please|oui|d accord|parfait|bon|bien|allez|donc|vale|perfecto|venga"
        + "|ja|gut|perfekt|also|va bene|perfetto|dai|sim|certo|perfeito"
    private static let asides = "the|a|l|la|now|maintenant|ahora|jetzt|ora|adesso|agora"
    private static let phrases = [
        "(?:full|complete|total|entire|absolute) autonomy", "autonomy full",
        "(?:pleine|totale|entiere|toute|absolue|complete) autonomie", "autonomie (?:pleine|totale|entiere|absolue|complete)",
        "(?:completa|plena|toda|total|absoluta|piena|totale|assoluta) autonomia", "autonomia (?:completa|plena|total|absoluta|piena|totale|assoluta)",
        "(?:volle[nr]?|vollstandige[nr]?|komplette[nr]?|totale[nr]?|absolute[nr]?) autonomie",
        "(?:fully|completely|totally|entirely) autonomous(?:ly)?", "(?:completement|totalement|entierement|pleinement) autonomes?",
        "(?:totalmente|completamente|plenamente|pienamente) autonom[oa]", "(?:voll|vollig|vollstandig|komplett|total) autonom",
    ].joined(separator: "|")
    private static let before = [
        "you (?:now )?(?:have|have got|get|got)", "youve got", "(?:you are|youre)(?: now)?(?: in| on)?", "you can (?:go|be|work(?: in| with)?)",
        "(?:i|im|i am)(?: now)? (?:give|giving|grant|granting) you", "i (?:leave|want) you(?: in| with| to be| to have)?", "give yourself", "lets go", "in", "with",
        "(?:go|be|take|assume|stay|switch to|work|act|continue|keep going)",
        "(?:go|work|act|stay|run|keep|carry|continue|proceed|finish|handle|do (?:it|this|that|all|everything|the rest))(?: .*)? (?:in|into|on|with|to)",
        "(?:tu as|vous avez|tu es|vous etes)(?: en)?", "je (?:te|vous) (?:donne|laisse|fais)(?: en)?", "tu peux .*(?:en|etre)", "sois|vas y", "en|avec",
        "(?:passe[zr]?|travaille[zr]?|continue[zr]?|avance[zr]?|reste[zr]?|bosse|fais|fini[st]|termine|gere|vas y|y)(?: .*)? (?:en|avec)",
        "(?:tienes|te doy|trabaja|con|en|se)", "te dejo(?: con| en)?", "(?:trabaja|sigue|continua|avanza|termina|haz\\w*)(?: .*)? (?:con|en)",
        "(?:du hast|du bist|ich gebe dir|arbeite|sei|in|mit)", "(?:arbeite|mach|erledige)(?: .*)? (?:in|mit)",
        "(?:hai|ti do|sei|sii|lavora|in|con)", "ti lascio(?: in)?", "(?:lavora|continua|procedi|vai|finisci|fai)(?: .*)? (?:in|con)",
        "(?:voce )?tem", "(?:te dou|dou te|seja|trabalhe|com|em)", "(?:trabalh[ea]|continu[ea]|siga|termine|faca|faz)(?: .*)? (?:com|em)",
    ].joined(separator: "|")
    /// Until when, why, or a goodbye.
    private static let after = [
        "until|till?|tonight|today|now|overnight|while|during|from now|since|because|so|as|please|pls|thanks?|good|bye|see|go|i|im|ill|ive|we|except|unless",
        "(?:for|on|over|with) (?:now|tonight|today|the (?:night|evening|day|weekend|rest)|this (?:evening|weekend)|all|everything|it all|a (?:few|while)|\\d+)",
        "jusqu\\w*|ce soir|cette nuit|pendant|durant|depuis|car|tant|maintenant|merci|stp|svp|bonne|a (?:demain|plus|tout)|je?|toute la nuit|sauf",
        "(?:pour|sur) (?:tout|le reste|ce soir|la nuit|cette nuit|maintenant)",
        "hasta|esta noche|hoy|ahora|mientras|durante|porque|gracias|buenas|me|yo|voy|toda la noche|salvo|excepto",
        "(?:por|para|sobre) (?:favor|ahora|hoy|la noche|esta noche|todo|el resto)",
        "bis|heute|jetzt|solange|wahrend|weil|bitte|danke|gute|ich|die ganze nacht|uber nacht|ausser", "fur (?:heute|jetzt|die nacht|alles|den rest)",
        "fino|finche|stanotte|stasera|oggi|ora|adesso|mentre|perche|grazie|buona\\w*|io|vado|tutta la notte|tranne",
        "(?:per|su) (?:favore|ora|adesso|oggi|la notte|stanotte|tutto|il resto)",
        "ate|hoje|esta noite|agora|enquanto|obrigad[oa]|boa|eu|vou|exceto", "(?:por|para) (?:favor|agora|hoje|a noite|tudo|o resto)",
    ].joined(separator: "|")

    private static let takenBack = compiled("^(?:no|nope|nah|not (?:yet|now|today|tonight)|never ?mind|non(?: merci)?|pas (?:encore|maintenant|ce soir)"
        + "|todavia no|aun no|nein(?: danke)?|noch nicht|nicht jetzt|non ancora|nao|ainda nao)$")
    private static let aboutMerges = compiled(#"#\d|\b(?:merg\w*|land(?:ing)?|queue|ship|prs?|pull requests?|fus[io]\w*|mergen|gemergt|mescl\w*)\b"#)
    private static let keeping = compiled(#"\b(?:"# + [
        "not|dont|never|no|nothing|none|without|cant|cannot|wont|shouldnt|stop|waits?|hold|leave|ask me|myself|ill|except|unless|apart from",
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
