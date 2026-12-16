import NiruxCore

struct SessionRoute: Hashable {
    let id: String
    let binding: AgentBinding?

    init(id: String, binding: AgentBinding? = nil) {
        self.id = id
        self.binding = binding
    }

    @MainActor
    init(_ agent: AgentRow, in list: TaskList) {
        id = agent.task?.id ?? agent.id
        binding = agent.task.flatMap { _ in list.binding(for: agent.id) }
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

    func space(of route: SessionRoute) -> NiruxCloud.Space? {
        if let binding = route.binding { return task(for: binding)?.space }
        return cards.first { $0.id == route.id }?.space ?? tasks.first { $0.id == route.id }?.space
    }
}
