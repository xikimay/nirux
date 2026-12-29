import Foundation

public enum TurnProse {
    /// A list item's text without its marker ("- ", "* ", "+ ", "1. ",
    /// "12) "); nil for another line.
    public static func listItemText(_ line: String) -> String? {
        if let marker = ["- ", "* ", "+ "].first(where: line.hasPrefix) { return String(line.dropFirst(marker.count)) }
        let digits = line.prefix { $0.isNumber }
        guard (1...3).contains(digits.count) else { return nil }
        let rest = line.dropFirst(digits.count)
        return rest.hasPrefix(". ") || rest.hasPrefix(") ") ? String(rest.dropFirst(2)) : nil
    }

    public enum LineKind: Equatable {
        /// What the agent writes to the user.
        case prose
        /// A heading, a table row, a quote (`>`) or a rule.
        case other
        /// A fence, a line inside one, or an indented code block.
        case code
        /// Where `excerpt` left out the middle of a long message.
        case gap
        case blank
    }

    /// The message's lines, last first, with what each is. Fences are
    /// counted from the end: an excerpt may have lost the start of a
    /// block, never its end. Indented code is as Markdown has it: four
    /// spaces or a tab, not going on with a paragraph, outside a list.
    /// The one reader of `questionLine`, `lastLine` and `quotedSentence`.
    public static func linesFromTheEnd(of message: String) -> [(trimmed: String, kind: LineKind)] {
        let lines = message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var fenced = [Bool](repeating: false, count: lines.count)
        var inFence = false
        for index in lines.indices.reversed() {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                fenced[index] = true
            } else {
                fenced[index] = inFence
            }
        }
        var kinds: [(trimmed: String, kind: LineKind)] = []
        var inList = false
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let previous = kinds.last?.kind
            let kind: LineKind
            if fenced[index] {
                kind = .code
                if !isIndented(line) { inList = false }
            } else if trimmed.isEmpty {
                kind = .blank
            } else if trimmed == "[…]" {
                kind = .gap
            } else if isIndented(line), !inList, previous != .prose {
                kind = .code
            } else {
                kind = isProse(trimmed) ? .prose : .other
                if !isIndented(line) { inList = listItemText(trimmed) != nil }
            }
            kinds.append((trimmed, kind))
        }
        return kinds.reversed()
    }

    /// Four spaces or a tab in front.
    private static func isIndented(_ line: Substring) -> Bool {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        return indent.contains("\t") || indent.count >= 4
    }

    /// Not a quote, a table row, a Markdown heading (`#` to `######` and a
    /// space: "#298 is green" is prose) or a rule (`---`, `***`).
    private static func isProse(_ line: String) -> Bool {
        guard !line.hasPrefix(">"), !line.hasPrefix("|") else { return false }
        let hashes = line.prefix { $0 == "#" }.count
        if (1...6).contains(hashes), line.dropFirst(hashes).first == " " || line.count == hashes { return false }
        if line.count >= 3, let first = line.first, "-*_".contains(first), line.allSatisfy({ $0 == first || $0 == " " }) {
            return false
        }
        return true
    }

    /// Without the sentences before it. A point a small letter follows
    /// ("etc. shall I") ends none.
    public static func lastSentence(of line: String) -> String {
        let before = line.range(of: #"(?s)^.*[.!?][*_"')\]]*\s++(?=\P{Ll})"#, options: .regularExpression)
        return String(line[(before?.upperBound ?? line.startIndex)...])
    }

    public static func endsWithQuestionMark(_ line: String) -> Bool {
        var scalars = Array(line.unicodeScalars)
        while let last = scalars.last, !isQuestionMark(last), isTrailingDecoration(last) { scalars.removeLast() }
        return scalars.last.map(isQuestionMark) ?? false
    }

    /// "?", fullwidth "？", Arabic "؟", "‽", "⁉", and the question mark
    /// emoji.
    private static func isQuestionMark(_ scalar: Unicode.Scalar) -> Bool {
        ["?", "\u{FF1F}", "\u{061F}", "\u{203D}", "\u{2049}", "\u{2753}", "\u{2754}"].contains(scalar)
    }

    /// Whitespace, "!", closing quotes and brackets (Western, German, CJK),
    /// Markdown emphasis, emoji and their joiners and variation selectors
    /// (not the ASCII digits, `#` and `*` Unicode also counts as emoji). A
    /// backtick isn't: a "?" inside inline code asks nothing.
    private static func isTrailingDecoration(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isWhitespace || "!\"'»”’“‘)]}>*_~」』）】〉》".unicodeScalars.contains(scalar) { return true }
        if [0xFE0F, 0xFE0E, 0x200D, 0x20E3].contains(scalar.value) || (0xE0020...0xE007F).contains(scalar.value) { return true }
        return scalar.value > 0x7F && scalar.properties.isEmoji
    }
}

extension TurnProse {
    /// Protocol 7 reports a turn boundary, even for an acknowledgement. Only
    /// the closing prose (possibly followed by choices) can ask for input.
    public static func asksForReply(_ message: String) -> Bool {
        for line in linesFromTheEnd(of: message) {
            guard line.kind == .prose else { continue }
            let item = listItemText(line.trimmed)
            let text = (item ?? line.trimmed).trimmingCharacters(in: CharacterSet(charactersIn: "*_ "))
            let end = text.components(separatedBy: ". ").last ?? text
            let sentence = end.lowercased().replacingOccurrences(of: "’", with: "'")
            if endsWithQuestionMark(sentence), sentence.contains(where: \.isLetter),
               !sentence.contains("://"), !["\"", "«", "“", "'"].contains(where: sentence.hasPrefix),
               !["»", "”", "\""].contains(where: sentence.hasSuffix) { return true }
            if requestsInput(sentence) { return true }
            if item == nil { return false }
        }
        return false
    }

    private static func requestsInput(_ sentence: String) -> Bool {
        let requests = [
            "please confirm", "please choose", "please select", "please provide", "please approve",
            "let me know which", "i need your approval", "i need your confirmation", "i need your input",
            "can you", "could you", "merci de confirmer", "merci de choisir", "confirme-moi", "dis-moi",
            "choisis", "peux-tu", "pouvez-vous", "j'attends ton accord", "j'attends votre accord",
            "j'ai besoin de ton accord", "j'ai besoin de ta confirmation", "j'ai besoin de votre confirmation"
        ]
        return requests.contains { request in
            guard sentence.hasPrefix(request) else { return false }
            return sentence.dropFirst(request.count).first.map { !$0.isLetter } ?? true
        }
    }
}
