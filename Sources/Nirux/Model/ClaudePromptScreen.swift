import Foundation

/// Claude Code's prompt box as its screen shows it, with the offer it may
/// make beside it at a turn's end ("Teach auto mode about your
/// environment?"). No hook reports that offer and the session record says
/// idle, yet it takes the text typed at the prompt, and Enter accepts it.
struct ClaudePromptScreen: Equatable {
    /// A menu lies between the box and a rule of its own: above the box on
    /// the alternate screen, under its status line otherwise.
    let showsOffer: Bool

    /// The offer draws after the hook that ends the turn: until this long
    /// after it, a screen without one says nothing. With other Stop hooks
    /// still running it draws later, but text typed until then is read as a
    /// prompt first.
    static let settleTime: TimeInterval = 1

    /// Nil when `screen`, the rows on screen one per line, shows no prompt
    /// box. Only Claude Code draws from the first column: what it and the
    /// user write, rules included, is indented.
    init?(_ screen: String) {
        let rows = screen.split(separator: "\n", omittingEmptySubsequences: false)
        guard let top = rows.indices.last(where: { Self.isRule(rows[$0]) && rows[safe: $0 + 1]?.hasPrefix("❯") == true }),
              let bottom = rows[(top + 1)...].firstIndex(where: Self.isRule)
        else { return nil }
        let above = rows[..<top].reversed().prefix(while: Self.isIndented)
        let isRuledAbove = rows[..<top].dropLast(above.count).last.map(Self.isRule) == true
        let status = rows[(bottom + 1)...].prefix(while: Self.isIndented)
        let isRuledBelow = rows[safe: status.endIndex].map(Self.isRule) == true
        let below = isRuledBelow ? rows[(status.endIndex + 1)...].prefix(while: Self.isIndented) : []
        showsOffer = isRuledAbove && above.contains(where: Self.isPickedOption) || below.contains(where: Self.isPickedOption)
    }

    /// Across the screen, the session's name near its end if it has one.
    private static func isRule(_ row: Substring) -> Bool {
        row.wholeMatch(of: #/──+( .+ ─+)?\s*/#) != nil
    }

    private static func isIndented(_ row: Substring) -> Bool {
        row.first?.isWhitespace ?? true
    }

    private static func isPickedOption(_ row: Substring) -> Bool {
        row.prefixMatch(of: #/ +❯ \d+\. /#) != nil
    }
}
