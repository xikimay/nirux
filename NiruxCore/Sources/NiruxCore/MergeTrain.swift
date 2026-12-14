/// A merge train: one pull request that lands several in one CI run.
public enum MergeTrain {
    /// Every train's branch starts with it.
    public static let branchPrefix = "nirux-train/"

    /// Past it, a train's candidates are only tried in their order.
    public static let searchLimit = 12

    /// Two candidates, whichever comes first.
    public struct Pair: Hashable, Sendable {
        public let first: Int
        public let second: Int

        public init(_ one: Int, _ other: Int) {
            first = min(one, other)
            second = max(one, other)
        }
    }

    /// What is known of a train's candidates, each named by its place in
    /// the order they are preferred in.
    public struct Candidates: Equatable, Sendable {
        public var count: Int
        /// How many, first in the order, already left a train for a
        /// conflict: none leaves this one for a candidate after it.
        public var waited: Int
        /// Pairs that conflict once both are merged on the base.
        public var conflicts: Set<Pair>
        /// The candidates whose commits each one holds: it rides only with them.
        public var needs: [Int: Set<Int>]
        /// Those that ride with no other: a conflict with the base, commits
        /// of a pull request that isn't a candidate.
        public var barred: Set<Int>

        public init(count: Int, waited: Int = 0, conflicts: Set<Pair> = [], needs: [Int: Set<Int>] = [:], barred: Set<Int> = []) {
            self.count = count
            self.waited = waited
            self.conflicts = conflicts
            self.needs = needs
            self.barred = barred
        }

        func allows(_ riders: Set<Int>) -> Bool {
            riders.isDisjoint(with: barred)
                && riders.allSatisfy { needs[$0, default: []].isSubset(of: riders) }
                && !conflicts.contains { riders.contains($0.first) && riders.contains($0.second) }
        }
    }

    /// The best riders `candidates` allows (see `isBetter`), in their
    /// order; nil past `searchLimit`.
    public static func riders(of candidates: Candidates) -> [Int]? {
        guard candidates.count <= searchLimit else { return nil }
        var best: [Int] = []
        for mask in 0..<(1 << max(0, candidates.count)) {
            let riders = (0..<candidates.count).filter { mask & (1 << $0) != 0 }
            guard candidates.allows(Set(riders)), isBetter(riders, than: best, waited: candidates.waited) else { continue }
            best = riders
        }
        return best
    }

    /// Whether `riders` make a better train than `others`: first those
    /// that waited, in their order; then the most riders; then the earlier
    /// ones. Both sorted.
    public static func isBetter(_ riders: [Int], than others: [Int], waited: Int) -> Bool {
        let (mine, theirs) = (Set(riders), Set(others))
        if let first = (0..<waited).first(where: { mine.contains($0) != theirs.contains($0) }) { return mine.contains(first) }
        if riders.count != others.count { return riders.count > others.count }
        return riders.lexicographicallyPrecedes(others)
    }

    /// `riders` in the order they merge: as given, each after those it needs.
    public static func mergeOrder(_ riders: [Int], needs: [Int: Set<Int>]) -> [Int] {
        var ordered: [Int] = []
        var left = riders
        while let next = left.firstIndex(where: { needs[$0, default: []].intersection(left).subtracting([$0]).isEmpty }) {
            ordered.append(left.remove(at: next))
        }
        // A loop of needs has no order: as given.
        return ordered + left
    }
}
