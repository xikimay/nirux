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

    /// Whether `state` still speaks of what the agent does. `ended`: the agent works no more.
    func stands(_ state: State, while turn: UUID?, ended: Bool) -> Bool {
        switch state {
        case .requested: true
        case .stopped, .returned: turn == nil || turn == offer.turn
        case .resumed: !ended
        case .refused(.turnOver): turn == nil && !ended
        case .failed: turn == offer.turn
        case .refused, .expired, .unconfirmed: turn == offer.turn || turn == nil && !ended
        }
    }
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

    /// Nothing reached the agent, or it runs another turn since.
    var allowsAnother: Bool {
        switch self {
        case .refused(.alreadyAsked): false
        case .refused, .expired, .failed, .resumed: true
        // Why: a second Escape can do something else in the agent's terminal.
        case .requested, .stopped, .returned, .unconfirmed: false
        }
    }
}

extension NiruxCloud.DirectInterrupt {
    var isFinal: Bool { state != .queued && state != .claimed }

    /// Whether what the journal says next makes this outcome old news.
    func isOver(at next: NiruxCloud.EntryData) -> Bool {
        let ended = switch next {
        case .waitOpened, .status("idle"), .status("stopped"): true
        default: false
        }
        return switch AgentStop.State(self) {
        case .resumed: ended
        case .stopped, .returned: next == .status("working") || next == .status("stopped")
        default: ended || next == .status("working")
        }
    }
}

extension TaskList {
    /// The turn a Stop would reach now. The Mac names none while the agent asks something.
    func stopOffer(_ task: String, status: NiruxCloud.Status?) -> NiruxCloud.DirectTurn? {
        guard status == .working, let row = tasks.first(where: { $0.id == task }), row.owner == .mac, row.wanted == .mac,
              !row.requiresLeadAccess || destination(task) != nil,
              let offer = row.directInterruptV1, isFresh(offer) else { return nil }
        return offer
    }

    /// The turn the agents of the home offer to stop, under the rules of the thread.
    func stopOffer(_ task: NiruxCloud.TaskSummary) -> NiruxCloud.DirectTurn? {
        guard let offer = stopOffer(task.id, status: Self.status(task)),
              stopState(in: task.id, status: Self.status(task), history: ThreadHistory(journal(of: task)))?.allowsAnother != false else { return nil }
        return offer
    }

    /// What became of the Stop asked from this iPhone.
    func askedStop(_ task: NiruxCloud.TaskSummary) -> AgentStop.State? {
        stops[task.id] == nil ? nil : stopState(in: task.id, status: Self.status(task), history: ThreadHistory(journal(of: task)))
    }

    private func isFresh(_ offer: NiruxCloud.DirectTurn) -> Bool {
        guard let seen = try? Date(offer.seenAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else { return false }
        return (readAt ?? .now).timeIntervalSince(seen) < 30
    }

    /// What to say of the last Stop, from here or from another phone. The journal has the last word.
    func stopState(in task: String, status: NiruxCloud.Status?, history: ThreadHistory) -> AgentStop.State? {
        let turn = tasks.first { $0.id == task }?.directInterruptV1
        let asked = stops[task]
        let own = asked.flatMap { asked -> AgentStop.State? in
            let said = history.interrupts[asked.id].flatMap { $0.isFinal ? AgentStop.State($0) : nil }
            if said != nil, history.stop?.id != asked.id { return nil }
            return asked.stands(said ?? asked.state, while: turn?.turn, ended: turn == nil && status != .working) ? said ?? asked.state : nil
        }
        guard let last = history.stop, last.id != asked?.id, !last.isFinal || own == nil || own == .refused(.alreadyAsked) else { return own }
        // Why: without its Mac, a Stop asked before a relaunch or elsewhere has nobody left to finish it.
        guard last.isFinal else { return turn.map(isFresh) == true ? .requested : .unconfirmed }
        // Why: the journal names no turn. While one can be stopped, this outcome is an older one's.
        let state = AgentStop.State(last)
        return !state.allowsAnother && stopOffer(task, status: status) != nil ? nil : state
    }

    /// The turn the server names now, without waiting for the journals a whole load reads.
    private func readRow(of task: String) async throws -> NiruxCloud.TaskSummary? {
        let rows = if visits[task] == nil {
            try await link.call { try await $0.phoneListing() }.tasks
        } else {
            try await link.call { try await $0.leads() }
        }
        return rows.first { $0.id == task }
    }

    /// Asks once, then asks where it stands until the server or the journal knows. Nil once this Stop is nobody's here.
    @discardableResult
    func stopTurn(_ offer: NiruxCloud.DirectTurn, in task: String) async -> AgentStop.State? {
        guard let activation = notes.activation, stops[task]?.state != .requested else { return nil }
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
            return state
        }
        let moved = AgentStop.State.failed(String(localized: "The conversation changed. Check the Mac before sending."))
        var offer = offer
        if readAt.map({ Date.now.timeIntervalSince($0) > 10 }) ?? true {
            do {
                guard let row = try await readRow(of: task) else { return settle(moved) }
                guard let current = row.directInterruptV1, current.turn == offer.turn else {
                    refresh(after: activation)
                    return settle(.refused(.turnOver))
                }
                offer = current
                if stops[task]?.id == id { stops[task]?.offer = current }
            } catch {
                return settle(.failed(reading(error)))
            }
        }
        let deadline = Date.now.addingTimeInterval(40)
        var (reached, claims, why) = (false, 0, "")
        for _ in 0..<20 where Date.now < deadline {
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
                return settle(reached ? .unconfirmed : moved)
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
            if let state = said() { return settle(state) }
        }
        return settle(reached ? .unconfirmed : .failed(why))
    }

    /// Asks again for the Stops the network left without an answer: the server may never have had them.
    func followStops(_ activation: UUID) {
        for (task, stop) in stops where stop.state == .unconfirmed && !deliveringStops.contains(stop.id) {
            guard ThreadHistory(journals[task] ?? []).interrupts[stop.id]?.isFinal != true else { continue }
            deliveringStops.insert(stop.id)
            let visit = visits[task]
            Task {
                defer { deliveringStops.remove(stop.id) }
                let receipt = try? await withJournal(task, activation: activation, visit: visit) {
                    try await $0.interrupt(stop.offer, id: stop.id, in: task)
                }
                guard let receipt, receipt.isFinal, notes.isActive(activation), stops[task]?.id == stop.id else { return }
                stops[task]?.state = .init(receipt)
            }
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
