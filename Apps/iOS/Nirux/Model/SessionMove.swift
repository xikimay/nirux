import Foundation
import NiruxCore

/// A session this iPhone asks a machine to go on with, its Mac out of reach.
struct SessionMove: Equatable {
    enum Stage: Equatable {
        case asking
        /// The server moved it: the next list says where it is.
        case taken
        /// Why it didn't go, or may not have.
        case failed(String, at: Date)
        /// Nothing left to say of it: asked again for this copy, it is the same one.
        case over
    }

    /// The same one until the server answers: it moves the session once.
    let id: UUID
    let copy: Int?
    let machine: NiruxCloud.Machine
    var stage = Stage.asking

    var problem: String? { if case .failed(let problem, _) = stage { problem } else { nil } }
    var isUnderway: Bool { stage == .asking || stage == .taken }

    /// What a session whose Mac is out of reach can go on from, and where: no machine once it only says how the last move went.
    struct Offer {
        let copy: NiruxCloud.NewestCopy?
        let machines: [NiruxCloud.Machine]
    }
}

extension TaskList {
    func moveOffer(_ task: NiruxCloud.TaskSummary) -> SessionMove.Offer? {
        // Why: a Lead works with its Mac's own tools.
        guard task.owner == .mac, task.wanted == .mac, !task.requiresLeadAccess else { return nil }
        let machines = task.copy != nil && isMacAway(task) ? machines(for: task) : []
        return machines.isEmpty && moves[task.id]?.stage ?? .over == .over ? nil : .init(copy: task.copy, machines: machines)
    }

    func isMoving(_ task: String) -> Bool { moves[task]?.isUnderway == true }

    private func machines(for task: NiruxCloud.TaskSummary) -> [NiruxCloud.Machine] {
        guard let agent = task.agent.flatMap(NiruxCloud.Agent.init(rawValue:)) else { return [] }
        return starts.listing?.machines.filter { $0.active && $0.agents.contains(agent) } ?? []
    }

    /// Whether the Mac of a session is out of reach, as far as the last readings say: the server has the last word.
    private func isMacAway(_ task: NiruxCloud.TaskSummary) -> Bool {
        if isAway(task) { return true }
        guard let readAt else { return false }
        let known = starts.listing?.macs ?? []
        let macs = starts.isFresh(at: readAt) ? known : []
        // Why: a Mac whose switch is off is heard from once an hour.
        if !macs.isEmpty, macs.allSatisfy({ $0.offer.on && !$0.active }) { return true }
        // Why: among several Macs, nothing says whose session this is.
        if known.count < 2 {
            if macs.first?.active == true { return false }
            if case .agentsAway = silence, awayMac != nil { return true }
        }
        // Why: an idle session's Mac renews this address every 30 seconds, later when macOS slows it down.
        return task.directMessagesV1?.seenAt.flatMap(ISO8601Timestamp.date).map { readAt.timeIntervalSince($0) > 600 } == true
    }

    /// Whether the session went on there. Asked again after an unknown answer, it moves once.
    @discardableResult
    func move(_ task: NiruxCloud.TaskSummary, to machine: NiruxCloud.Machine) async -> Bool {
        guard let activation = notes.activation, !isMoving(task.id), let offer = moveOffer(task), let copy = offer.copy?.number,
              offer.machines.contains(machine) else { return false }
        let last = moves[task.id]
        let isSame = last?.copy == copy && last?.machine.id == machine.id
        let move = SessionMove(id: isSame ? last?.id ?? UUID() : UUID(), copy: copy, machine: machine)
        moves[task.id] = move
        let next = await ask(move, from: copy, of: task.id, activation: activation)
        guard notes.isActive(activation), moves[task.id]?.id == move.id else { return false }
        moves[task.id] = next
        await load()
        return next.isUnderway
    }

    private func ask(_ move: SessionMove, from copy: Int, of task: String, activation: UUID) async -> SessionMove {
        var next = move
        // Why: once the session left, a message still on this iPhone would wait for its Mac.
        guard await emptyOutbox(task) else {
            next.stage = .failed(String(localized: "A message is still on this iPhone. Send it again or cancel it, then continue."), at: .now)
            return next
        }
        do {
            _ = try await withJournal(task, activation: activation, visit: nil) {
                try await $0.continueTask(task, from: copy, on: move.machine.id, id: move.id)
            }
            next.stage = .taken
        } catch {
            let failure = error as? NiruxCloudClient.Failure
            next.stage = .failed(failure?.words(on: move.machine.name) ?? reading(error), at: .now)
            guard failure?.isConflict == true, let row = try? await readRow(of: task) else { return next }
            await loadStarts()
            // Why: a refused move is over, the next one is another.
            next = SessionMove(id: UUID(), copy: row.copy?.number, machine: move.machine, stage: next.stage)
        }
        return next
    }

    /// Drops what the list just read makes old news. `taken`: the moves the server had taken before it was read.
    func settleMoves(_ taken: [String: SessionMove]) {
        for (id, move) in moves {
            guard move.stage != .asking, let task = tasks.first(where: { $0.id == id }) else { continue }
            if task.owner != .mac || task.wanted != .mac || task.copy?.number != move.copy || move.stage == .taken && taken[id] == move {
                moves[id] = nil
            } else if case .failed(_, let at) = move.stage, moveOffer(task)?.machines.isEmpty != false,
                      Date.now.timeIntervalSince(at) > outcomeStays / .seconds(1) {
                moves[id]?.stage = .over
            }
        }
    }
}

extension NiruxCloudClient.Failure {
    /// Why `machine` doesn't take a session; nil: the server's own words say it.
    func words(on machine: String) -> String? {
        guard case .turnedDown(let why, _) = self else { return nil }
        return switch why {
        case .macHeard: String(localized: "Your Mac answered a moment ago. Try again in two minutes.")
        case .newerCopy: String(localized: "Your Mac left a newer copy. Try again to go on from it.")
        case .noCopy: String(localized: "The server has no copy of this session any more. It goes on once your Mac is back.")
        case .machineAway: String(localized: "\(machine) is out of reach. Try again later.")
        case .agentNotReady: String(localized: "The agent isn’t ready on \(machine).")
        case .notTheMacs, .notOffered, .noRepository, .idUsed: nil
        }
    }
}
