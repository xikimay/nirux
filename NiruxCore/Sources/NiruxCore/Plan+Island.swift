import Foundation

extension Plan {
    /// What the Lead island says, in the plan's order: what the Lead proposed, the Lead's line now, the user's
    /// to-dos, then the Lead's other lines and the planned sessions.
    public struct Island: Hashable, Sendable {
        public var proposed: [Proposed]
        public var now: Line?
        public var toDos: [Line]
        public var next: [Line]
    }

    /// The proposals going into one feature, or into none.
    public struct Proposed: Hashable, Sendable {
        /// Nil: into no feature.
        public var feature: String?
        /// A feature the plan doesn't have yet: the first line taken makes it.
        public var isNewFeature: Bool
        public var proposals: [Proposal]
    }

    public var island: Island {
        let open = lines.flatMap { [$0] + $0.descendants }.filter { !$0.isChecked }
        let lead = open.filter { $0.kind == .lead }
        return Island(
            proposed: proposed, now: lead.first, toDos: open.filter { $0.kind == .todo },
            next: Array(lead.dropFirst()) + open.filter(\.isPlanned)
        )
    }

    /// By feature, in the order the Lead first proposed into each.
    private var proposed: [Proposed] {
        proposals.reduce(into: []) { groups, proposal in
            let (feature, isNew) = feature(of: proposal.place)
            let index = groups.firstIndex { group in
                switch (group.feature, feature) {
                case (nil, nil): true
                case let (title?, other?): title.matches(other)
                default: false
                }
            }
            if let index {
                groups[index].proposals.append(proposal)
            } else {
                groups.append(Proposed(feature: feature, isNewFeature: isNew, proposals: [proposal]))
            }
        }
    }

    /// The feature a line put in `place` goes into, and whether the plan has it yet.
    private func feature(of place: Place) -> (title: String?, isNew: Bool) {
        switch place {
        case .top: (nil, false)
        case .feature(let title, _): feature(titled: title).map { ($0.title, false) } ?? (title, true)
        case .under(let id): (lines.first { $0.kind == .feature && ($0.id == id || $0.descendants.contains { $0.id == id }) }?.title, false)
        }
    }
}