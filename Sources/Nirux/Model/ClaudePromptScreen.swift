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
        // By bytes: several times faster than by characters, on the main thread.
        let rows = screen.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map(Substring.init)
        let rules = rows.indices.filter { Self.isRule(rows[$0]) }
        let boxTops = rules.filter { rows[safe: $0 + 1]?.hasPrefix("❯") == true }
        // The status line lies under these.
        let boxBottoms = boxTops.compactMap { top in rules.first { $0 > top } }
        showsOffer = rules.contains { rule in
            !boxBottoms.contains(rule) && rows[(rule + 1)...].prefix(while: Self.isIndented).contains(where: Self.isPickedOption)
        }
        guard showsOffer || !boxTops.isEmpty else { return nil }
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
