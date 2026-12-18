import Foundation
import NiruxCore

struct SessionRoute: Hashable {
    let id: String
    let binding: AgentBinding?
    let cardSpace: String?
    /// The question its thread opens on, ready to write or only to read.
    private(set) var question: NiruxCloud.Wait?
    private(set) var writes: Bool
    /// The visit its thread reads: the next one needs another route.
    let visit: UUID?

    init(id: String, binding: AgentBinding? = nil, visit: UUID? = nil) {
        self.id = id
        self.binding = binding
        self.visit = visit
        question = nil
        writes = false
        cardSpace = nil
    }

    @MainActor
    init(id: String, in list: TaskList) {
        self.init(id: id, visit: list.notes.readings.visit(id))
    }

    @MainActor
    init?(_ request: TaskRequest, writes: Bool, in list: TaskList) {
        guard case .reply = request.wait.ask, let current = request.current(in: list),
              !writes || (request.availability(in: list) == .open && list.suggests(request.wait, in: current)) else { return nil }
        id = current.id
        binding = list.binding(of: id)
        cardSpace = nil
        question = request.wait
        self.writes = writes
        visit = request.visit
    }

    /// The same thread, read at `question` or opened as usual.
    func aiming(at question: NiruxCloud.Wait?) -> Self {
        var route = self
        route.question = question
        route.writes = false
        return route
    }

    @MainActor
    func isCurrent(in list: TaskList) -> Bool {
        question == nil || visit == list.notes.readings.visit(id)
    }

    /// A closed question stays, so its reply never moves to another destination.
    /// One hidden, or answered with nothing left to send, opens the thread as usual.
    @MainActor
    func question(in list: TaskList) -> NiruxCloud.Wait? {
        guard let question, isCurrent(in: list), let task = list.tasks.first(where: { $0.id == id }),
              !list.isHidden(question, in: task) else { return nil }
        let answered = list.isAnswered(question, in: task) || list.journal(of: task).contains {
            if $0.seq > question.opened, case .message(.user, _, question.id?, _) = $0.data { true } else { false }
        }
        return answered && !list.notes.value.draftReplies(id).contains(question.id) ? nil : question
    }

    @MainActor
    init(_ agent: AgentRow, in list: TaskList) {
        question = nil
        writes = false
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

    /// The space Back returns to, when it isn't the one of `route`.
    func origin(of route: SessionRoute, in path: [SessionRoute]) -> NiruxCloud.Space? {
        guard let index = path.lastIndex(of: route) else { return nil }
        let back = index > 0 ? space(of: path[index - 1]) : shownSpace
        return back?.id == space(of: route)?.id ? nil : back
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
