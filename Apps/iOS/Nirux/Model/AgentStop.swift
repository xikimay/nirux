import Foundation

/// A Stop asked from this iPhone, for the turn it showed.
struct AgentStop: Equatable, Sendable {
    enum Refusal: String, Sendable {
        case permission, turnOver, agentAway, expired, other
    }

    enum State: Equatable, Sendable {
        case requested
        case stopped
        /// A message the agent hadn't read yet started its next turn.
        case resumed
        case refused(Refusal)
        case unconfirmed
        /// It never left this iPhone.
        case failed(String)
    }

    let id: UUID
    let turn: String
    var state: State = .requested

    fileprivate func stands(while turn: String?) -> Bool {
        switch state {
        case .requested: true
        case .stopped, .unconfirmed: turn == nil || turn == self.turn
        case .resumed: turn != nil
        case .refused, .failed: turn == self.turn
        }
    }
}

/// What this iPhone can stop, by task, and what became of what it asked.
struct AgentStops {
    /// The running turns whose Mac takes a Stop.
    private(set) var turns: [String: String] = [:]
    private(set) var asked: [String: AgentStop] = [:]

    mutating func runs(_ turn: String?, in task: String) {
        turns[task] = turn
        if asked[task]?.stands(while: turn) == false { asked[task] = nil }
    }

    /// Nil without a running turn, or while an earlier Stop may still reach it.
    mutating func ask(in task: String, id: UUID) -> AgentStop? {
        guard canStop(task), let turn = turns[task] else { return nil }
        let stop = AgentStop(id: id, turn: turn)
        asked[task] = stop
        return stop
    }

    mutating func hear(_ state: AgentStop.State, of id: UUID, in task: String) {
        guard asked[task]?.id == id else { return }
        asked[task]?.state = state
        runs(turns[task], in: task)
    }

    func canStop(_ task: String) -> Bool {
        guard let turn = turns[task] else { return false }
        guard let stop = asked[task], stop.turn == turn else { return asked[task]?.state != .requested }
        return switch stop.state {
        case .refused, .failed: true
        // Why: a second Escape can do something else in the agent's terminal.
        case .requested, .stopped, .resumed, .unconfirmed: false
        }
    }
}

extension TaskList {
    func stopTurn(in task: String) async {
        guard let send = sendStop, let activation = notes.activation, let stop = stops.ask(in: task, id: UUID()) else { return }
        let state: AgentStop.State
        do {
            state = try await send(stop, task)
        } catch {
            let why = reading(error)
            let offline = (error as? URLError)?.code == .notConnectedToInternet
            state = Self.deliveryUnconfirmed(error) && !offline ? .unconfirmed : .failed(why)
        }
        guard notes.isActive(activation) else { return }
        stops.hear(state, of: stop.id, in: task)
    }
}
