/// What waits for the user on the Lead's row, said on one line.
struct LeadReview: Hashable {
    /// The most urgent first.
    enum Kind: CaseIterable {
        case brokenProofs, bricks, rules
    }

    /// Bricks a proof of which failed the last check.
    var brokenProofs = 0
    /// Bricks, then rules, the Lead proposed.
    var bricks = 0
    var rules = 0

    var kinds: [Kind] { Kind.allCases.filter { count(of: $0) > 0 } }

    /// "A proof broke" before any proposal; "5 proposals" for bricks and
    /// rules together; nil when nothing waits.
    var title: String? {
        kinds == [.bricks, .rules] ? "\(bricks + rules) proposals" : kinds.first.map(title(of:))
    }

    func title(of kind: Kind) -> String {
        let count = count(of: kind)
        return switch kind {
        case .brokenProofs: count == 1 ? "A proof broke" : "\(count) proofs broke"
        case .bricks: count == 1 ? "Brick proposed" : "\(count) bricks proposed"
        case .rules: count == 1 ? "Rule proposed" : "\(count) rules proposed"
        }
    }

    func menuTitle(of kind: Kind) -> String {
        let count = count(of: kind)
        return switch kind {
        case .brokenProofs: count == 1 ? "Review Broken Proof…" : "Review \(count) Broken Proofs…"
        case .bricks: count == 1 ? "Review Brick…" : "Review \(count) Bricks…"
        case .rules: count == 1 ? "Review Rule…" : "Review \(count) Rules…"
        }
    }

    /// Everything that waits, and what the last daily pass read: the line
    /// takes its place.
    func toolTip(dailyPassNote: String?) -> String {
        (kinds.map { "\(title(of: $0)): \(explanation(of: $0))" } + [dailyPassNote].compactMap(\.self)).joined(separator: "\n")
    }

    private func explanation(of kind: Kind) -> String {
        switch kind {
        case .brokenProofs: "agents stopped getting that brick. A second failed check closes it."
        case .bricks: "facts the Lead proved, for agents to build on. No agent gets one before you validate it."
        case .rules: "for the space brief, from a defect the Lead found twice. Nothing reaches the brief without you."
        }
    }

    private func count(of kind: Kind) -> Int {
        switch kind {
        case .brokenProofs: brokenProofs
        case .bricks: bricks
        case .rules: rules
        }
    }
}
