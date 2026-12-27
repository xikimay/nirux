import Foundation

/// What one decision of the user's changed, to take it back.
public struct KnowledgeChange: Equatable, Sendable {
    let before: KnowledgeStore.Loaded
    let after: KnowledgeStore.Loaded

    public init(from before: KnowledgeStore.Loaded, to after: KnowledgeStore.Loaded) {
        self.before = before
        self.after = after
    }

    /// The bricks it brought in, to stand or to wait for the user.
    public var added: [KnowledgeBrick] {
        after.ordered.map(\.brick).filter { leavesStanding($0.id) && (before.bricks[$0.id] == nil || before.state(of: $0.id).closedAt != nil) }
            + after.state.proposals.map(\.brick).filter { brick in !before.state.proposals.contains { $0.id == brick.id } }
    }

    public func leavesStanding(_ id: String) -> Bool { after.bricks[id] != nil && after.state(of: id).closedAt == nil }
}

extension KnowledgeStore.Loaded {
    /// Without what `change` changed, the rest as it is now; nil when any of
    /// it moved on since (a failure it cleared was checked again), or another
    /// brick rests on one it added.
    public func undoing(_ change: KnowledgeChange) -> KnowledgeStore.Loaded? {
        let (before, after) = (change.before, change.after)
        var undone = self
        for (id, decided) in after.state.bricks where before.state.bricks[id] != decided {
            guard let current = state.bricks[id], current.checked(as: decided) == decided else { return nil }
            let old = before.state.bricks[id]
            guard old?.failedAt == nil || current.checkedAt == decided.checkedAt else { return nil }
            undone.state.bricks[id] = old?.checked(as: current)
        }
        for id in after.bricks.keys where before.bricks[id] == nil {
            guard !bricks.values.contains(where: { $0.restsOn?.contains(id) == true }) else { return nil }
            undone.bricks[id] = nil
        }
        for proposal in before.state.proposals {
            guard let decided = after.state.proposals.first(where: { $0.id == proposal.id }), decided != proposal else { continue }
            guard let index = state.proposals.firstIndex(of: decided) else { return nil }
            undone.state.proposals[index] = proposal
        }
        // A proposal that waits again still holds its message.
        let requests: [TimeInterval] = after.state.bricks.compactMap { id, decided in
            let waits = before.state.proposals.contains { $0.id == id && $0.askedAt == decided.askedAt }
            return waits || decided.askedAt == before.state.bricks[id]?.askedAt ? nil : decided.askedAt
        }
        if !requests.isEmpty { undone.state.undoneRequests = ((undone.state.undoneRequests ?? []) + requests).suffix(KnowledgeStore.maxUndone) }
        let dismissed = Set(after.state.dismissedFlags ?? []).subtracting(before.state.dismissedFlags ?? [])
        undone.state.dismissedFlags?.removeAll(where: dismissed.contains)
        return undone
    }
}

private extension BrickState {
    /// With `other`'s last check that held: one may come between a decision
    /// and its undo.
    func checked(as other: BrickState) -> BrickState {
        var state = self
        state.checkedAt = other.checkedAt
        state.checkedTip = other.checkedTip
        return state
    }
}
