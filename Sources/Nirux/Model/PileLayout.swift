import Foundation

/// The bricks above the one at the bottom of a pile, as layers of titles
/// (docs/design/knowledge-bricks.md, "Piles"). A title is never cut: the
/// bricks whose title has no room are folded together, last of their layer.
struct PileLayout: Equatable {
    struct Block: Equatable {
        /// One brick, or the folded ones with all that rests on them.
        let ids: [String]
        /// Nil for a single brick.
        let foldTitle: String?
        let hasBrokenProof: Bool
        /// 1 just above the bottom.
        let layer: Int
        let x: CGFloat
        let width: CGFloat
    }

    static let gap: CGFloat = 3
    static let inset: CGFloat = 8
    static let foldWidth: CGFloat = 44

    let blocks: [Block]
    var layers: Int { blocks.map(\.layer).max() ?? 0 }

    /// `titleWidth`: what a brick's block needs for its title, whole.
    init(above pile: KnowledgePile, width: CGFloat, titleWidth: (String) -> CGFloat) {
        blocks = Self.blocks(pile.above, x: Self.inset, width: width - 2 * Self.inset, layer: 1, titleWidth: titleWidth)
    }

    private static func blocks(
        _ piles: [KnowledgePile], x: CGFloat, width: CGFloat, layer: Int, titleWidth: (String) -> CGFloat
    ) -> [Block] {
        let needed = piles.map { titleWidth($0.id) }
        func room(for count: Int) -> CGFloat {
            let isFolding = count < piles.count
            return width - (isFolding ? foldWidth : 0) - gap * CGFloat(isFolding ? count : max(0, count - 1))
        }
        let count = (0...piles.count).last { needed.prefix($0).reduce(0, +) <= room(for: $0) } ?? 0
        let equal = count == 0 ? 0 : floor(room(for: count) / CGFloat(count))
        let isEven = needed.prefix(count).allSatisfy { $0 <= equal }
        let spare = count == 0 ? 0 : floor((room(for: count) - needed.prefix(count).reduce(0, +)) / CGFloat(count))
        var next = x
        var blocks: [Block] = []
        for (pile, needed) in zip(piles, needed).prefix(count) {
            let own = isEven ? equal : needed + spare
            blocks.append(Block(
                ids: [pile.id], foldTitle: nil, hasBrokenProof: pile.standing == .proofBroke, layer: layer, x: next, width: own
            ))
            blocks += Self.blocks(pile.above, x: next + inset, width: own - 2 * inset, layer: layer + 1, titleWidth: titleWidth)
            next += own + gap
        }
        let folded = piles.dropFirst(count)
        if !folded.isEmpty {
            blocks.append(Block(
                ids: folded.flatMap(\.ids),
                foldTitle: count > 0 ? "+\(folded.count)" : folded.count == 1 ? "1 rests on it" : "\(folded.count) rest on it",
                hasBrokenProof: folded.contains(where: \.hasBrokenProof), layer: layer, x: next, width: x + width - next
            ))
        }
        return blocks
    }
}

extension KnowledgePile {
    /// It, then all that rests on it.
    var ids: [String] { [id] + above.flatMap(\.ids) }
}
