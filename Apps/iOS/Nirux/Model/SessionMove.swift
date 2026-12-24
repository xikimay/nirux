import Foundation
import NiruxCore

/// A session this iPhone asks a machine to go on with, its Mac out of reach.
struct SessionMove: Equatable {
    /// The same one until the server answers: it moves the session once.
    let id: UUID
    let copy: Int
    let machine: String
    var isSending = true
    /// Why it didn't go, or may not have.
    var problem: String?

    /// What a session whose Mac is out of reach can go on from, and where.
    struct Offer {
        let copy: NiruxCloud.NewestCopy
        let machines: [NiruxCloud.Machine]

        /// The machine the session is on its way to.
        func destination(of move: SessionMove?) -> NiruxCloud.Machine? {
            guard let move, move.isSending, move.copy == copy.number else { return nil }
            return machines.first { $0.id == move.machine }
        }
    }
}

extension TaskList {
    func moveOffer(_ task: NiruxCloud.TaskSummary) -> SessionMove.Offer? {
        // Why: a Lead works with its Mac's own tools.
        guard task.owner == .mac, task.wanted == .mac, !task.requiresLeadAccess, let copy = task.copy, isMacAway(task),
              let agent = task.agent.flatMap(NiruxCloud.Agent.init(rawValue:)) else { return nil }
        let machines = starts.listing?.machines.filter { $0.active && $0.agents.contains(agent) } ?? []
        return machines.isEmpty ? nil : .init(copy: copy, machines: machines)
    }

    /// Whether the Mac of a session is out of reach, as far as the last readings say: the server has the last word.
    private func isMacAway(_ task: NiruxCloud.TaskSummary) -> Bool {
        if isAway(task) { return true }
        if case .agentsAway = silence { return awayMac != nil }
        guard let readAt else { return false }
        let macs = starts.isFresh(at: readAt) ? starts.listing?.macs.filter(\.offer.on) ?? [] : []
        guard macs.isEmpty else { return macs.allSatisfy { !$0.active } }
        // Why: an idle session's Mac renews this address every 30 seconds, later when macOS slows it down.
        return task.directMessagesV1?.seenAt.flatMap(ISO8601Timestamp.date).map { readAt.timeIntervalSince($0) > 600 } == true
    }

    /// Whether the session went on there. Asked again after an unknown answer, it moves once.
    @discardableResult
    func move(_ task: NiruxCloud.TaskSummary, to machine: NiruxCloud.Machine) async -> Bool {
        guard let activation = notes.activation, let offer = moveOffer(task), offer.destination(of: moves[task.id]) == nil else { return false }
        let last = moves[task.id]
        let isSame = last?.copy == offer.copy.number && last?.machine == machine.id
        let move = SessionMove(id: isSame ? last?.id ?? UUID() : UUID(), copy: offer.copy.number, machine: machine.id)
        moves[task.id] = move
        do {
            _ = try await withJournal(task.id, activation: activation, visit: nil) {
                try await $0.continueTask(task.id, from: move.copy, on: move.machine, id: move.id)
            }
            // Why: it stays on its way until the list says where it is.
            await load()
            return true
        } catch {
            guard notes.isActive(activation) else { return false }
            var problem = reading(error)
            if case NiruxCloudClient.Failure.answered(status: 409, _) = error {
                await load()
                await loadStarts()
                guard notes.isActive(activation) else { return false }
                let newest = tasks.first { $0.id == task.id }?.copy?.number
                problem = newest == move.copy
                    ? String(localized: "Your Mac answered a moment ago. Try again in two minutes.")
                    : String(localized: "Your Mac left a newer copy. Try again to go on from it.")
            }
            moves[task.id]?.isSending = false
            moves[task.id]?.problem = problem
            return false
        }
    }
}
