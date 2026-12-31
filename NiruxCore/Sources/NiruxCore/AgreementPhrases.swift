import Foundation

/// The words of a yes, of a no and of a question that asks to merge, or to
/// start or clean up a task, without accents or case. A whole message or
/// nothing: a yes with a condition, a typo that isn't a letter held down or an
/// unknown word is left to the user.
enum AgreementPhrases {
    private static let longest = 60
    private static let commandMarks: Set<Character> = ["/", "!", "#", "@"]
    private static let yesMarks = Set(",.;:!¡'’…-()\"👍👌✅".unicodeScalars)

    /// "Don't merge" says no whatever was asked. A yes needs a question that
    /// asks to merge, start or clean up; "stop" needs that no other was.
    static func word(_ message: String, answering question: Agreement.Question) -> Agreement.Word {
        guard message.count <= longest, let first = message.first, !commandMarks.contains(first),
              !message.contains(where: { TurnProse.endsWithQuestionMark(String($0)) }) else { return .other }
        let act = if case .toAct(let asked) = question { asked.kind } else { Agreement.Act.Kind?.none }
        let verbs = act.map { $0 == .start ? starts : cleanups } ?? merges
        let known = act == nil ? known : known.union(verbs).union(taskNouns)
        let words = words(of: message, known: known)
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
        let named = words.indices.filter { merges.contains(words[$0]) || verbs.contains(words[$0]) }
        // "Don't merge", "merge pas" but not "start, don't merge", "stop the merge queue" but not "don't merge, start it".
        let refused = named.reduce(into: Set<Int>()) { refused, index in
            if negations.contains(at(index - 1)) || negations.contains(at(index + 1)) && !named.contains(index + 2)
                || refused.contains(index - 1) && merges.contains(words[index])
                || articles.contains(at(index - 1)) && halts.contains(at(index - 2)) { refused.insert(index) }
        }
        // "Don't merge it, queue it" is no no.
        if !refused.isEmpty || says(halts, gerunds) { return refused.count == named.count ? .no : .other }
        if question == .somethingElse || act != nil && says(merges) { return .other }
        let isAsked = question != .unknown
        if says(negations) || says(noes) || says(halts) {
            // "No, do it."
            if says(yeses) || says(verbs) || says(acts) && !says(negations) { return .other }
            return isAsked || says(halts) ? .no : .other
        }
        return isAsked && (says(yeses) || says(verbs) || says(acts)) && message.allSatisfy(fitsYes) ? .yes : .other
    }

    /// "Don't merge", not "stop merging".
    static func negates(_ message: String) -> Bool { !negations.isDisjoint(with: words(of: message, known: known)) }

    private static func words(of message: String, known: Set<String>) -> [String] {
        folded(message).replacingOccurrences(of: "'", with: "").split { !$0.isLetter && !$0.isNumber }.map { heldLetterReleased($0, known: known) }
    }

    /// Not a contrary emoji. An approving one can carry a skin tone. (No
    /// `CharacterSet`: on some macOS its unions drop emoji.)
    private static func fitsYes(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character.isWhitespace || character.unicodeScalars.first.map(yesMarks.contains) == true
    }

    static func mergesAsked(in question: String) -> [(repository: String?, number: Int)] {
        let text = asked(question).replacingOccurrences(of: #"[*`]"#, with: "", options: .regularExpression)
        guard let listed = listed(in: text, by: asking) else { return [] }
        return reference.matches(in: listed, range: NSRange(listed.startIndex..., in: listed)).compactMap { match in
            guard let number = Range(match.range(at: 2), in: listed).flatMap({ Int(listed[$0]) }) else { return nil }
            return (Range(match.range(at: 1), in: listed).map { String(listed[$0]) }, number)
        }
    }

    static func actsAsked(in question: String, repository: String?) -> Agreement.NamedActs? {
        let text = quoteMarks.reduce(asked(question)) { (text: String, mark: (pattern: String, quote: String)) in
            text.replacingOccurrences(of: mark.pattern, with: mark.quote, options: .regularExpression)
        }
        let kinds: [(Agreement.Act.Kind, NSRegularExpression)] = [(.start, askingToStart), (.cleanup, askingToCleanUp)]
        return kinds.lazy.compactMap { kind, asking in
            listed(in: text, by: asking).map { .init(kind, Set(tasks(listed: $0, repository: repository.map(name) ?? ""))) }
        }.first
    }

    private static func tasks(listed: String, repository: String) -> [String] {
        taskName.matches(in: listed, range: NSRange(listed.startIndex..., in: listed)).compactMap { match in
            guard let range = Range(match.range, in: listed) else { return nil }
            let task = name(listed[range].trimmingCharacters(in: ["\""]))
            return task.wholeMatch(of: /#\d+/) == nil ? task : repository + task
        }
    }

    /// A title, a branch or a pull request, as two texts that name the same one
    /// have it. No asterisk: one may be Markdown's.
    static func name(_ text: String) -> String {
        folded(text).replacingOccurrences(of: "*", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The question itself, a link to a pull request as `owner/name#12`.
    private static func asked(_ question: String) -> String {
        folded(TurnProse.lastSentence(of: question)).replacingOccurrences(
            of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression
        ).replacingOccurrences(
            of: #"https?://[^/\s]+/([^/\s]+/[^/\s]+)/pull/(\d+)[^\s?,;)*`"”»]*"#, with: "$1#$2", options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What `asking` lists, when nothing around it asks anything else.
    private static func listed(in text: String, by asking: NSRegularExpression) -> String? {
        guard text.last == "?",
              let match = asking.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let before = Range(match.range(at: 1), in: text), let list = Range(match.range(at: 2), in: text),
              text[before].range(of: opening, options: .regularExpression) != nil,
              text[list.upperBound...].range(of: ending, options: .regularExpression) != nil else { return nil }
        return String(text[list])
    }

    private static func folded(_ text: String) -> String {
        text.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// "yesss" is "yes"; "pass" is a word, not "pas".
    private static func heldLetterReleased(_ word: Substring, known: Set<String>) -> String {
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
    /// Said of a task only when the question asked to start or clean one up.
    private static let starts = group("start begin launch lance lancez demarre demarrez")
    private static let cleanups = group("clean cleanup nettoie nettoyez remove delete supprime supprimez")
    private static let taskNouns = group("up task tasks worktree worktrees branch branches tache taches branche")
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

    private static let mergeVerbs = "merg(?:e|ing|er|ez|en)|land(?:ing)?|queu(?:e|ing|eing)|ship(?:ping)?|fusionn(?:e|er|es|ez)|fusion(?:ar|e)"
        + "|mesclar|unire"
    private static let mergeLinks = "the|merge|merge of|train|train with|train for|queue|pull|requests?|prs?|both|these|now|next|la|le|les|file"
        + "|train avec|train pour|de|du|des|ces|el|los|die|den"
    /// No parentheses: they may hold a condition.
    private static let named = #"(?:[\w.-]+/[\w.-]+)?#\d+\b"#
    /// What comes before the verb, then what it names right after it.
    private static func asking(to verbs: String, _ links: String, _ named: String) -> NSRegularExpression {
        compiled(
            #"(?s)^(.*?)\b(?:\#(verbs))\b(?:[\s:,(]+(?:\#(links))\b)*[\s:(]+"#
                + #"(\#(named)(?:(?:\s*[,&+]|\s+(?:and|et|y|und|e|then|puis)\b)+\s*\#(named))*)"#
        )
    }
    private static let asking = asking(to: mergeVerbs, mergeLinks, named)
    /// A title in quotes, bold or code, or a branch.
    private static let quoted = #"(?:"[^"\n]{1,200}"|\b[\w.-]+/[\w./-]*\w)"#
    private static let askingToStart = asking(
        to: "start(?:ing)?|launch(?:ing)?|lanc(?:e|er)|demarr(?:e|er)",
        "the|a|an|new|sub-?tasks?|tasks?|agents?|sessions?|both|these|now|on|for|la|le|les|une?|des|nouvelles?|sous-taches?|taches?|sur|pour",
        quoted
    )
    /// Closing a row may keep its files, so "close" asks for no cleanup.
    private static let askingToCleanUp = asking(
        to: "clean(?:ing)? up|nettoyer|nettoie|(?:remov(?:e|ing)|delet(?:e|ing)|supprim(?:e|er))(?: (?:the|le|les))? worktrees?",
        "the|tasks?|worktrees?|branch(?:es)?|pull|requests?|prs?|both|these|now|and|of|for|la|le|les|et|de|du|des|taches?|branches?",
        "(?:\(named)|\(quoted))"
    )
    private static let taskName = compiled("\(named)|\(quoted)")
    /// All to `"`, once each. Bold that holds the whole question is none.
    private static let quoteMarks: [(pattern: String, quote: String)] = [
        (pattern: #"\*\*([^*?]+)\*\*"#, quote: "\"$1\""), (#"\*+"#, ""), (#"[“”„«»`]"#, "\""), (#""\s*""#, "\""),
    ]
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
