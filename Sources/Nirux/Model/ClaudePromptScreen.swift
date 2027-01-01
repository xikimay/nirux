import Foundation

/// Claude Code's prompt box as its screen shows it, with the offer it may
/// make beside it at a turn's end ("Teach auto mode about your
/// environment?"). No hook reports that offer and the session record says
/// idle, yet it takes the text typed at the prompt, and Enter accepts it.
struct ClaudePromptScreen: Equatable {
    /// A menu lies under a rule of its own, above the box or under its status
    /// line. In a short terminal the box is cut, not the menu.
    let showsOffer: Bool

    /// The offer draws after the hook that ends the turn: until this long
    /// after it, a screen without one says nothing. With other Stop hooks
    /// still running it draws later, but text typed until then is read as a
    /// prompt first.
    static let settleTime: TimeInterval = 1

    /// Nil when `screen`, the rows on screen one per line, shows neither the
    /// prompt box nor an offer. Only Claude Code draws from the first column:
    /// what it and the user write, rules included, is indented.
    init?(_ screen: String) {
        let (rows, rules) = Self.rows(of: screen)
        let boxTops = rules.filter { rows[safe: $0 + 1]?.hasPrefix("❯") == true }
        // The status line lies under these.
        let boxBottoms = boxTops.compactMap { top in rules.first { $0 > top } }
        showsOffer = rules.contains { rule in
            !boxBottoms.contains(rule) && rows[(rule + 1)...].prefix(while: Self.isIndented).contains(where: Self.isPickedOption)
        }
        guard showsOffer || !boxTops.isEmpty else { return nil }
    }

    /// Its rows, and which are Claude Code's own rules.
    fileprivate static func rows(of screen: String) -> (rows: [Substring], rules: [Int]) {
        // By bytes: several times faster than by characters, on the main thread.
        let rows = screen.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map(Substring.init)
        return (rows, rows.indices.filter { isRule(rows[$0]) })
    }

    /// Across the screen, the session's name near its end if it has one.
    private static func isRule(_ row: Substring) -> Bool {
        row.hasPrefix("──") && row.wholeMatch(of: #/──+( .+ ─+)?\s*/#) != nil
    }

    private static func isIndented(_ row: Substring) -> Bool {
        row.first?.isWhitespace ?? true
    }

    private static func isPickedOption(_ row: Substring) -> Bool {
        row.prefixMatch(of: #/ +❯ \d+\. /#) != nil
    }
}

/// What Claude Code's prompt box holds, on a screen with no other full-width
/// rule than the box's two: a menu, a dialog or a status line's own rule
/// would hide or take what is typed there.
struct ClaudePromptBox {
    private let rows: ArraySlice<Substring>
    private let width: Int

    init?(_ screen: String) {
        let (rows, rules) = ClaudePromptScreen.rows(of: screen)
        guard rules.count == 2 else { return nil }
        width = Self.cells(rows[rules[0]].trimmingCharacters(in: .whitespaces))
        self.rows = rows[(rules[0] + 1)..<rules[1]]
    }

    var isEmpty: Bool { rows.count == 1 && Self.unspaced(rows.joined()) == "❯" }

    /// What it holds, its wrapped rows joined; nil when it shows part of it
    /// only (too tall, or a mark in place of a long paste or a picture), or
    /// Claude's hint that messages wait elsewhere.
    var text: String? {
        guard rows.first?.hasPrefix("❯") == true,
              rows.joined().firstMatch(of: #/\[(Image|Pasted text) #\d+|^❯\sPress up to edit queued messages\s*$/#) == nil else { return nil }
        let lines = rows.map { $0.dropFirst(2).replacing(#/\s+$/#, with: "") }
        return zip(lines, lines.dropFirst()).reduce(String(lines[0])) { $0 + separator(after: $1.0, before: $1.1) + $1.1 }
    }

    /// Claude Code 2.1.358 wraps two cells short of its rule: at a word, or
    /// inside one longer than a row.
    private func separator(after row: Substring, before next: Substring) -> String {
        let room = width - 4, used = Self.cells(row)
        let word = next.prefix { !$0.isWhitespace }
        guard !word.isEmpty, used + 1 + Self.cells(word) > room else { return "\n" }
        let last = row.split(whereSeparator: \.isWhitespace).last ?? ""
        return used + Self.cells(word.prefix(1)) > room && Self.cells(last) + Self.cells(word) > room ? "" : " "
    }

    /// The columns `text` takes on screen: an ideograph or an emoji takes two.
    private static func cells(_ text: some StringProtocol) -> Int {
        text.reduce(0) { $0 + (String($1).range(of: #"[\p{ea=W}\p{ea=F}\x{FE0F}]"#, options: .regularExpression) == nil ? 1 : 2) }
    }

    /// Whether it holds `text`, pasted there, and nothing else, as Claude Code
    /// shows it: wrapped anywhere, its last rows only when too tall, a mark in
    /// place of a long one or of each picture whose path is a line of its own.
    func holds(_ text: String) -> Bool {
        let shown = Self.unspaced(rows.joined())
        let isWhole = shown.first == "❯"
        let held = isWhole ? shown.dropFirst() : shown[...]
        if isWhole ? held == Self.unspaced(text) : !held.isEmpty && Self.unspaced(text).hasSuffix(held) { return true }
        let pictureMark = #/\[Image#\d+\]/#
        var pictures = held.matches(of: pictureMark).count
        let words = held.replacing(pictureMark, with: "")
        guard isWhole else {
            let lines = text.split(separator: "\n"), others = lines.filter { $0.first != "/" }
            return !words.isEmpty && pictures <= lines.count - others.count && Self.unspaced(others.joined()).hasSuffix(words)
        }
        let lines = text.split(separator: "\n").filter { line in
            guard pictures > 0, line.first == "/" else { return true }
            pictures -= 1
            return false
        }
        return words == Self.unspaced(lines.joined()) || words.wholeMatch(of: #/\[Pastedtext#\d+(\+\d+lines?)?\]/#) != nil
    }

    /// Without spaces, which wrapping moves, nor what shows nothing, which a screen may drop.
    private static func unspaced(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint }))
    }
}

enum MissionPromptBox {
    /// Only the box between two rules, never a line in the conversation.
    static func isEmpty(_ screen: String, agent: CodingAgent) -> Bool? {
        switch agent {
        case .claude: return ClaudePromptBox(screen)?.isEmpty
        case .agy:
            let (rows, rules) = ClaudePromptScreen.rows(of: screen)
            guard rules.count == 2, rules[1] > rules[0] + 1,
                  rows[rules[0]] == rows[rules[1]] else { return nil }
            let prompt = rows[rules[0] + 1].trimmingCharacters(in: .whitespaces)
            guard prompt.hasPrefix(">") else { return nil }
            return rules[1] == rules[0] + 2 && prompt == ">"
        default: return nil
        }
    }
}
