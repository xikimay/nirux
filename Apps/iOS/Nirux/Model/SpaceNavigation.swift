import NiruxCore

struct SessionRoute: Hashable {
    let id: String
    let binding: AgentBinding?
    let cardSpace: String?

    init(id: String, binding: AgentBinding? = nil) {
        self.id = id
        self.binding = binding
        cardSpace = nil
    }

    @MainActor
    init(_ agent: AgentRow, in list: TaskList) {
        switch agent {
        case .journal(_, let task):
            id = task.id
            binding = list.binding(of: task.id)
            cardSpace = nil
        case .card(let card):
            id = card.id
            binding = nil
            cardSpace = card.space.id
        }
    }
}

extension TaskList {
    func restorableSpace(_ route: SessionRoute) -> String? {
        guard notes.activation != nil, !unread.contains(route.id) else { return nil }
        if let binding = route.binding {
            guard binding.taskID == route.id else { return nil }
            return task(for: binding)?.space?.id
        }
        return tasks.first { $0.id == route.id && $0.role == nil && $0.owner == $0.wanted }?.space?.id
    }

    func card(for route: SessionRoute) -> NiruxCloud.AgentPresence? {
        cards.first { $0.id == route.id && $0.space.id == route.cardSpace }
    }

    func space(of route: SessionRoute) -> NiruxCloud.Space? {
        if let binding = route.binding { return task(for: binding)?.space }
        if route.cardSpace != nil { return card(for: route)?.space }
        return tasks.first { $0.id == route.id && !$0.requiresLeadAccess }?.space
    }
}
