import Foundation
import NiruxCore

/// A Stop asked from this iPhone, for the turn it showed.
struct AgentStop: Equatable {
    enum State: Equatable {
        case requested
        case stopped
        /// The agent went on at once with a message it already had.
        case resumed
        /// The message went back in the prompt on the Mac.
        case returned
        case refused(NiruxCloud.DirectReason?)
        case expired
        case unconfirmed
        /// It never left this iPhone, or the server didn't take it.
        case failed(String)
    }

    let id: UUID
    var offer: NiruxCloud.DirectTurn
    var state: State = .requested
    /// The server said all it will of it.
    var isSettled = false

    /// The journal has the last word.
    func outcome(in history: ThreadHistory) -> State {
        history.interrupts[id].flatMap { $0.isFinal ? State($0) : nil } ?? state
    }

    /// Whether `state` still speaks of what the agent does. `ended`: the agent works no more.
    func stands(_ state: State, while turn: UUID?, ended: Bool) -> Bool {
        switch state {
        case .requested: true
        case .stopped, .returned: turn == nil || turn == offer.turn
        case .resumed: !ended
        case .refused(.turnOver): true
        case .refused, .expired, .unconfirmed, .failed: turn == offer.turn || turn == nil && !ended
        }
    }
}

/// How a Stop ended, as first seen here.
struct StopOutcome {
    /// The turn listed then.
    let turn: UUID?
    /// The user had time to read it.
    var isRead = false
}

extension AgentStop.State {
    init(_ interrupt: NiruxCloud.DirectInterrupt) {
        self = switch interrupt.state {
        case .queued, .claimed: .requested
        case .interrupted:
            switch interrupt.reason {
            case .resumed: .resumed
            case .returned: .returned
            default: .stopped
            }
        case .refused: .refused(interrupt.reason)
        case .expired: .expired
        case .uncertain: .unconfirmed
        }
    }

    /// It speaks of a turn that is over, beside an agent that may be in the next.
    var isBrief: Bool { self == .resumed || self == .refused(.turnOver) }

    var interrupted: Bool { self == .stopped || self == .resumed || self == .returned }

    /// Nothing reached the agent, whose turn still runs.
    // Why: a second Escape can do something else in the agent's terminal.
    var leavesTheTurn: Bool {
        switch self {
        case .refused(.turnOver), .refused(.alreadyAsked): false
        case .refused, .expired, .failed: true
        case .requested, .stopped, .resumed, .returned, .unconfirmed: false
        }
    }
}

extension NiruxCloud.DirectInterrupt {
    var isFinal: Bool { state != .queued && state != .claimed }

    /// Whether what the journal says next makes this outcome old news.
    func isOver(at next: NiruxCloud.EntryData) -> Bool {
        let ended = next == .status("idle") || next == .status("stopped")
        let waits = if case .waitOpened = next { true } else { false }
        return switch AgentStop.State(self) {
        case .resumed: ended || waits
        case .stopped, .returned: next == .status("working") || next == .status("stopped")
        case .refused(.question): ended || next == .status("working")
        default: ended || waits || next == .status("working")
        }
    }
}

extension TaskList {
    /// The turn a Stop would reach now: one that runs, and that no Stop is after.
    func stopOffer(_ task: String, status: NiruxCloud.Status?, history: ThreadHistory) -> NiruxCloud.DirectTurn? {
        guard status == .working, let row = tasks.first(where: { $0.id == task }), row.owner == .mac, row.wanted == .mac,
              !row.requiresLeadAccess || destination(task) != nil,
              let offer = row.directInterruptV1, isFresh(offer), history.stop?.isFinal != false else { return nil }
        if let asked = stops[task], asked.state == .requested || asked.offer.turn == offer.turn,
           !asked.outcome(in: history).leavesTheTurn { return nil }
        return offer
    }

    func stopOffer(_ task: NiruxCloud.TaskSummary) -> NiruxCloud.DirectTurn? {
        stopOffer(task.id, status: Self.status(task), history: ThreadHistory(journal(of: task)))
    }

    /// What became of the Stop asked from this iPhone.
    func askedStop(_ task: NiruxCloud.TaskSummary, evenRead: Bool = false) -> AgentStop.State? {
        guard stops[task.id] != nil else { return nil }
        return stopState(in: task.id, status: Self.status(task), history: ThreadHistory(journal(of: task)), evenRead: evenRead)
    }

    private func isFresh(_ offer: NiruxCloud.DirectTurn) -> Bool {
        guard let seen = try? Date(offer.seenAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else { return false }
        return (readAt ?? .now).timeIntervalSince(seen) < 30
    }

    /// What to say of the last Stop, from here or from another phone.
    func stopState(in task: String, status: NiruxCloud.Status?, history: ThreadHistory, evenRead: Bool = false) -> AgentStop.State? {
        let row = tasks.first { $0.id == task }
        // Why: these Stops went to its Mac.
        guard row?.owner != .cloud else { return nil }
        let turn = row?.directInterruptV1
        let asked = stops[task]
        let own = asked.flatMap { asked -> AgentStop.State? in
            let state = asked.outcome(in: history)
            if !evenRead, state.isBrief, outcomes[asked.id]?.isRead == true { return nil }
            if state == .unconfirmed, turn.map({ $0.turn == asked.offer.turn }) ?? (status == .working) { return state }
            if history.interrupts[asked.id]?.isFinal == true, history.stop?.id != asked.id { return nil }
            return asked.stands(state, while: turn?.turn, ended: turn == nil && status != .working) ? state : nil
        }
        guard let last = history.stop, last.id != asked?.id, !last.isFinal || own == nil || own == .refused(.alreadyAsked) else { return own }
        // Why: without its Mac, a Stop asked before a relaunch or elsewhere has nobody left to finish it.
        guard last.isFinal else { return turn.map(isFresh) == true ? .requested : .unconfirmed }
        let state = AgentStop.State(last)
        // Why: the journal names no turn. One that can be stopped is another than the one that was.
        let offers = stopOffer(task, status: status, history: history) != nil
        if offers, state.interrupted { return nil }
        guard let seen = outcomes[last.id] else { return state }
        if let turn, turn.turn != seen.turn { return nil }
        let holds = !offers && !state.isBrief && (status == .working || [.stopped, .returned].contains(state))
        return seen.isRead && !holds ? nil : state
    }

    /// The turn the server names now, without waiting for the journals a whole load reads.
    func readRow(of task: String) async throws -> NiruxCloud.TaskSummary? {
        let rows = if visits[task] == nil {
            try await link.call { try await $0.phoneListing() }.tasks
        } else {
            try await fetchLeads()?.filter(currentLead) ?? []
        }
        return rows.first { $0.id == task }
    }

    /// Asks once, then asks where it stands until the server or the journal knows. Nil once this Stop is nobody's here.
    @discardableResult
    func stopTurn(_ offer: NiruxCloud.DirectTurn, in task: String) async -> AgentStop.State? {
        let running = stops[task]?.outcome(in: ThreadHistory(journals[task] ?? []))
        guard let activation = notes.activation, running != .requested else { return nil }
        let visit = visits[task]
        let id = UUID()
        stops[task] = AgentStop(id: id, offer: offer)
        func said() -> AgentStop.State? {
            ThreadHistory(journals[task] ?? []).interrupts[id].flatMap { $0.isFinal ? .init($0) : nil }
        }
        func settle(_ state: AgentStop.State) -> AgentStop.State? {
            guard notes.isActive(activation), stops[task]?.id == id else { return nil }
            let state = said() ?? state
            stops[task]?.state = state
            if state.isBrief { noteOutcome(of: id, turn: stops[task]?.offer.turn) }
            return state
        }
        let moved = AgentStop.State.failed(String(localized: "The conversation changed. Check on your Mac."))
        var offer = offer
        let isOld = readAt.map { Date.now.timeIntervalSince($0) > 10 } ?? true
        do {
            // Why: a menu left open keeps the offer it opened with.
            guard let row = isOld ? try await readRow(of: task) : tasks.first(where: { $0.id == task }) else { return settle(moved) }
            guard let current = row.directInterruptV1, current.turn == offer.turn else {
                refresh(after: activation)
                // Why: a Mac can stop naming a turn that still runs.
                let isOver = row.directInterruptV1 != nil || [.idle, .stopped].contains(Self.status(row))
                return settle(isOver ? .refused(.turnOver) : .failed(String(localized: "Your Mac no longer offers to stop this turn. Check there.")))
            }
            offer = current
            if stops[task]?.id == id { stops[task]?.offer = current }
        } catch {
            return settle(.failed(reading(error)))
        }
        let deadline = Date.now.addingTimeInterval(40)
        var (reached, claims, why) = (false, 0, "")
        for _ in 0..<20 where Date.now < deadline {
            guard notes.isActive(activation), visits[task] == visit else { return settle(reached ? .unconfirmed : moved) }
            do {
                let receipt = try await withJournal(task, activation: activation, visit: visit) { [offer] in
                    try await $0.interrupt(offer, id: id, in: task)
                }
                reached = true
                if receipt.isFinal {
                    refresh(after: activation)
                    return settle(.init(receipt))
                }
                if receipt.state == .claimed { claims += 1 }
                // Why: the Mac answers about 5 s after it took a Stop.
                if claims > 5 { break }
            } catch is CancellationError {
                // Why: the conversation can change while the request is on its way.
                return settle(.unconfirmed)
            } catch {
                why = reading(error)
                switch Self.delivery(of: error) {
                case .never where !reached, .declined where !reached: return settle(.failed(why))
                case .declined: return settle(.unconfirmed)
                case .unknown: reached = true
                case .never, .later: break
                }
            }
            try? await stopPause(.seconds(2))
            guard notes.isActive(activation), stops[task]?.id == id else { return nil }
            if let state = said() {
                refresh(after: activation)
                return settle(state)
            }
        }
        return settle(reached ? .unconfirmed : .failed(why))
    }

    /// Asks again for the Stops the network left without an answer, while their turn runs: the server may never have had them.
    func followStops(_ activation: UUID) {
        for (task, stop) in stops where stop.state == .unconfirmed && !stop.isSettled {
            let turn = tasks.first { $0.id == task }?.directInterruptV1?.turn
            guard turn == stop.offer.turn, stop.outcome(in: ThreadHistory(journals[task] ?? [])) == .unconfirmed,
                  deliveringStops.insert(stop.id).inserted else { continue }
            let visit = visits[task]
            Task {
                defer { deliveringStops.remove(stop.id) }
                var answer = stop
                do {
                    let receipt = try await withJournal(task, activation: activation, visit: visit) {
                        try await $0.interrupt(stop.offer, id: stop.id, in: task)
                    }
                    guard receipt.isFinal else { return }
                    answer.state = .init(receipt)
                } catch {
                    guard !(error is CancellationError), Self.delivery(of: error) == .declined else { return }
                }
                answer.isSettled = true
                guard notes.isActive(activation), stops[task]?.id == stop.id else { return }
                stops[task] = answer
                if answer.state.isBrief { noteOutcome(of: stop.id, turn: stop.offer.turn) }
            }
        }
    }

    func noteOutcome(in journal: [NiruxCloud.Entry], of task: String) {
        for entry in journal.reversed() {
            guard case .interrupt(let stop) = entry.data else { continue }
            if stop.isFinal { noteOutcome(of: stop.id, turn: tasks.first { $0.id == task }?.directInterruptV1?.turn) }
            return
        }
    }

    private func noteOutcome(of stop: UUID, turn: UUID?) {
        guard outcomes[stop] == nil else { return }
        outcomes[stop] = StopOutcome(turn: turn)
        Task {
            try? await Task.sleep(for: outcomeStays)
            outcomes[stop]?.isRead = true
        }
    }

    private enum Delivery { case never, later, declined, unknown }

    /// What an error says of the request it answers.
    private static func delivery(of error: Error) -> Delivery {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: .never
        default:
            if case .answered(429, _) = error as? NiruxCloudClient.Failure { .later } else { deliveryUnconfirmed(error) ? .unknown : .declined }
        }
    }
}

extension NiruxCloud.TaskSummary {
    /// An older machine never starts a stopped session again.
    var takesMessagesAfterStop: Bool { machine?.machineStopV1 == true }

    /// Why its machine reads nothing sent now.
    func closing(_ digest: NiruxCloud.Digest?, status: NiruxCloud.Status?) -> ThreadState.Closing? {
        guard owner == .cloud else { return nil }
        if wanted == .mac { return .goingBack }
        // Why: after a Stop, an older machine still says how the turn ends.
        return status == .stopped || digest?.isStopAsked == true && !takesMessagesAfterStop ? .over : nil
    }

    /// What a Stop on its machine does, said before it is asked.
    var stopWarning: String {
        takesMessagesAfterStop
            ? String(localized: "Stops the agent now. You can message it later.")
            : String(localized: "Stops the agent now. You can’t message it after that. If the session began on your Mac, Resume Here brings it back there.")
    }
}
