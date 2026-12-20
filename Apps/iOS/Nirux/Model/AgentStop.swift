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
    let offer: NiruxCloud.DirectTurn
    var state: State = .requested

    /// Whether it still speaks of what the agent does.
    func stands(while turn: UUID?) -> Bool {
        switch state {
        case .requested: true
        case .failed: turn == offer.turn
        default: turn == nil || turn == offer.turn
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
        case .requested: false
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
              let offer = row.directInterruptV1, isFresh(offer) else { return nil }
        return offer
    }

    /// The turn the agents of the home offer to stop, under the rules of the thread.
    func stopOffer(_ task: NiruxCloud.TaskSummary) -> NiruxCloud.DirectTurn? {
        guard let offer = stopOffer(task.id, status: Self.status(task)),
              stopState(in: task.id, history: ThreadHistory(journal(of: task)))?.allowsAnother != false else { return nil }
        return offer
    }

    /// What became of the Stop asked from this iPhone.
    func askedStop(_ task: NiruxCloud.TaskSummary) -> AgentStop.State? {
        stops[task.id] == nil ? nil : stopState(in: task.id, history: ThreadHistory(journal(of: task)))
    }

    private func isFresh(_ offer: NiruxCloud.DirectTurn) -> Bool {
        guard let seen = try? Date(offer.seenAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else { return false }
        return (readAt ?? .now).timeIntervalSince(seen) < 30
    }

    /// What to say of the last Stop, from here or from another phone. The journal has the last word.
    func stopState(in task: String, history: ThreadHistory) -> AgentStop.State? {
        let row = tasks.first { $0.id == task }
        let turn = row?.directInterruptV1
        let state: AgentStop.State?
        if let asked = stops[task], history.interrupts[asked.id]?.isFinal != true {
            state = asked.stands(while: turn?.turn) ? asked.state : nil
        } else if let last = history.stop {
            // Why: without its Mac, a Stop asked before a relaunch or elsewhere has nobody left to finish it.
            state = last.isFinal || turn.map(isFresh) == true ? .init(last) : .unconfirmed
        } else {
            state = nil
        }
        // Why: a dialog opening takes the turn back, and the server only sees that turn as gone.
        if state == .refused(.turnOver), let row, Self.status(row) == .needsYou, digests[task]?.mayHaveLocalDialog == true {
            return .refused(.question)
        }
        return state
    }

    /// Asks once, then asks where it stands until the server or the journal knows.
    func stopTurn(_ offer: NiruxCloud.DirectTurn, in task: String) async {
        guard let activation = notes.activation, stops[task]?.state != .requested else { return }
        let visit = visits[task]
        let id = UUID()
        stops[task] = AgentStop(id: id, offer: offer)
        func settle(_ state: AgentStop.State) {
            if stops[task]?.id == id { stops[task]?.state = state }
        }
        var offer = offer
        if readAt.map({ Date.now.timeIntervalSince($0) > 10 }) ?? true {
            await load()
            guard notes.isActive(activation), stops[task]?.id == id else { return }
            guard let current = tasks.first(where: { $0.id == task })?.directInterruptV1, current.turn == offer.turn else {
                return settle(.refused(.turnOver))
            }
            offer = current
        }
        let deadline = Date.now.addingTimeInterval(40)
        var claims = 0
        for attempt in 0..<20 where Date.now < deadline {
            do {
                let receipt = try await withJournal(task, activation: activation, visit: visit) { [offer] in
                    try await $0.interrupt(offer, id: id, in: task)
                }
                settle(.init(receipt))
                if receipt.isFinal { return await load() }
                if receipt.state == .claimed { claims += 1 }
                // Why: the Mac answers about 5 s after it took a Stop.
                if claims > 5 { return settle(.unconfirmed) }
            } catch is CancellationError {
                return settle(.unconfirmed)
            } catch {
                let offline = (error as? URLError)?.code == .notConnectedToInternet
                let why = reading(error)
                if !Self.deliveryUnconfirmed(error) || offline && attempt == 0 { return settle(.failed(why)) }
            }
            try? await stopPause(.seconds(2))
            guard notes.isActive(activation), stops[task]?.id == id else { return }
            if ThreadHistory(journals[task] ?? []).interrupts[id]?.isFinal == true { return }
        }
        settle(.unconfirmed)
    }
}
