import AppKit

/// The open row's review passes: `CR ✓  PM ↻  CS ·  ADV ·`. A check ran
/// on HEAD, an arrow on an earlier commit, a dot never ran.
@MainActor
enum SidebarReviewBadgesRow {
    static func text(_ badges: ReviewBadges) -> NSAttributedString {
        let font = Theme.Font.caption
        let text = NSMutableAttributedString()
        for pass in ReviewPass.allCases {
            if text.length > 0 { text.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
            let isFresh = badges.isFresh(pass)
            let mark = isFresh ? "✓" : badges.runs[pass] == nil ? "·" : "↻"
            let color = isFresh ? Theme.SidebarColor.success : Theme.SidebarColor.textSecondary
            text.append(NSAttributedString(
                string: "\(pass.badge) \(mark)",
                attributes: [.font: font, .foregroundColor: color]
            ))
        }
        return text
    }

    nonisolated static func toolTip(_ badges: ReviewBadges, now: Date) -> String {
        ReviewPass.allCases.map { pass in
            guard let run = badges.runs[pass] else { return "\(pass.displayName): not run" }
            let ran = "\(pass.displayName): ran \(SidebarView.relativeAge(since: run.at, now: now)) ago"
                + " on \(run.head.prefix(7))"
            return badges.isFresh(pass) ? ran : ran + ", not the current HEAD"
        }.joined(separator: "\n")
    }
}
