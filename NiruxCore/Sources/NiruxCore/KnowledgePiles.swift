import Foundation

/// What a brick's status comes down to for the user. A closed brick has none.
public enum BrickStanding: Equatable, Sendable {
    case stands
    /// A proof failed the last check.
    case proofBroke
    /// Not given to agents until the user says it still holds.
    case onHold
}

extension BrickStatus {
    public var standing: BrickStanding? {
        switch self {
        case .open: .stands
        case .failing: .proofBroke
        case .expired, .suspect, .flagged: .onHold
        case .closed: nil
        }
    }
}

/// A brick and what rests on it (docs/design/knowledge-bricks.md, "Piles").
public struct KnowledgePile: Equatable, Sendable {
    public let id: String
    public let standing: BrickStanding
    /// Oldest first.
    public let above: [KnowledgePile]

    public init(id: String, standing: BrickStanding, above: [KnowledgePile] = []) {
        self.id = id
        self.standing = standing
        self.above = above
    }

    public var hasBrokenProof: Bool { standing == .proofBroke || above.contains(where: \.hasBrokenProof) }
}

extension KnowledgeStore.Loaded {
    /// The bricks not closed, each once: on the first brick it rests on that
    /// isn't closed either, else at the bottom of a pile. Piles where a proof
    /// broke come first; nothing else moves one from the order of validation.
    public func piles(now: TimeInterval, macOS: Int) -> [KnowledgePile] {
        var chains: [String: Chain] = [:]
        var standings: [String: BrickStanding] = [:]
        for id in bricks.keys { standings[id] = chain(of: id, now: now, macOS: macOS, cache: &chains)?.status.standing }
        let resting = Dictionary(grouping: ordered.filter { standings[$0.id] != nil }) { brick in
            brick.brick.restsOn?.first { standings[$0] != nil }
        }
        func piles(on base: String?) -> [KnowledgePile] {
            (resting[base] ?? []).compactMap { brick in
                standings[brick.id].map { KnowledgePile(id: brick.id, standing: $0, above: piles(on: brick.id)) }
            }
        }
        let all = piles(on: nil)
        return all.filter(\.hasBrokenProof) + all.filter { !$0.hasBrokenProof }
    }
}
