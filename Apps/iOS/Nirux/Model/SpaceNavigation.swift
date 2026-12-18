import Foundation
import NiruxCore

struct SessionRoute: Hashable {
    let id: String
    let binding: AgentBinding?
    let cardSpace: String?
    let reply: Asked?
    /// The visit its thread reads: the next one needs another route.
    let visit: UUID?

    init(id: String, binding: AgentBinding? = nil, visit: UUID? = nil) {
        self.id = id
        self.binding = binding
        self.visit = visit
        reply = nil
        cardSpace = nil
    }

    @MainActor
    init(id: String, in list: TaskList) {
        self.init(id: id, visit: list.notes.readings.visit(id))
    }

    @MainActor
    init?(reply request: TaskRequest, in list: TaskList) {
        guard case .reply = request.wait.ask, request.availability(in: list) == .open,
              let current = request.current(in: list), list.suggests(request.wait, in: current) else { return nil }
        id = current.id
        binding = list.binding(of: id)
        cardSpace = nil
        reply = request.id
        visit = request.visit
    }

    @MainActor
    func isCurrent(in list: TaskList) -> Bool {
        reply == nil || visit == list.notes.readings.visit(id)
    }

    @MainActor
    func question(in list: TaskList) -> NiruxCloud.Wait? {
        guard let reply, isCurrent(in: list),
              let task = list.tasks.first(where: { $0.id == id }),
              let question = list.digests[id]?.question, Asked(task, question) == reply,
              list.suggests(question, in: task) else { return nil }
        return question
    }

    @MainActor
    init(_ agent: AgentRow, in list: TaskList) {
        reply = nil
        visit = agent.task.flatMap { list.notes.readings.visit($0.id) }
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
        guard notes.activation != nil, !unread.contains(route.id), route.isCurrent(in: self) else { return nil }
        if let binding = route.binding {
            guard binding.taskID == route.id else { return nil }
            return task(for: binding)?.space?.id
        }
        return tasks.first { $0.id == route.id && $0.role == nil && $0.owner == $0.wanted }?.space?.id
    }

    /// The open question whose saved reply would otherwise stay behind an empty message.
    func draftedQuestion(in id: String) -> NiruxCloud.Wait? {
        guard let task = tasks.first(where: { $0.id == id }), let question = digests[id]?.question, suggests(question, in: task),
              notes.value.draftReplies(id).contains(question.id), notes.value.text(id).isEmpty, notes.value.pictures(id).isEmpty else { return nil }
        return question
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
