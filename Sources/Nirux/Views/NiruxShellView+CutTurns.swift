import AppKit
import NiruxCore
import os

// MARK: - Turns the Mac's sleep, a lost connection or a sign-out cut

/// The pace of `resumeCutTurns`.
struct CutTurnPace {
    var askedAt: TimeInterval = 0
    var answeredAt: TimeInterval = 0
    var isAsking = false
    /// Checks in a row, with no sleep in between, on a network that didn't
    /// resolve Claude's API: behind a proxy that resolves names itself, it
    /// never does.
    var unresolved = 0
    /// When a screen was last seen on.
    var screenOnAt: TimeInterval = 0
}

enum NetworkAnswer {
    case offline, connected
    /// Connected, and Claude's API resolves.
    case answers

    var hold: CutTurnHold? {
        switch self {
        case .offline: .noNetwork
        case .connected: .unresolved
        case .answers: nil
        }
    }
}

extension NiruxShellView {
    /// Between two agents sent on: after a wake, they don't all call Claude
    /// at the same second.
    static let cutTurnSpacing: TimeInterval = 5
    static let unresolvedChecksBeforeGoing = 3
    /// The server is asked every few seconds.
    private static let heardHereLasts: TimeInterval = 30

    /// Sends on, one at a time, the agents whose turn the Mac's sleep, a lost
    /// connection, or a sign-out the user has ended since cut, as Resume does,
    /// in the spaces whose "Resume work after a relaunch" is on: once a screen
    /// is on and the network answers.
    func resumeCutTurns(snapshot: ProcessSnapshot, now: TimeInterval = Date().timeIntervalSince1970) {
        if sideEffects.isScreenOn() { cutTurnPace.screenOnAt = now }
        guard !cutTurnPace.isAsking, !(0..<Self.cutTurnSpacing).contains(now - cutTurnPace.askedAt) else { return }
        guard let (task, column) = firstCutTurn(snapshot: snapshot, now: now) else { return cutTurnPace.unresolved = 0 }
        (cutTurnPace.askedAt, cutTurnPace.isAsking) = (now, true)
        if ![.noNetwork, .unresolved, .cloudSilent, .hooksUnread].contains(column.pty?.agentTurnFailure?.hold) { note(.askingNetwork, of: column, in: task) }
        let began = Date()
        Task { [weak self, weak task, weak column] in
            let answer = await self?.sideEffects.askNetwork()
            guard let self, let answer else { return }
            // The spacing runs from the answer: a lookup may be slow after a wake.
            cutTurnPace.askedAt += Date().timeIntervalSince(began)
            cutTurnPace.isAsking = false
            let sleptSince = sideEffects.sleptAt() > cutTurnPace.answeredAt
            cutTurnPace.unresolved = answer == .connected ? (sleptSince ? 0 : cutTurnPace.unresolved) + 1 : 0
            cutTurnPace.answeredAt = Date().timeIntervalSince1970
            // The hooks, the user or the lid may have moved meanwhile.
            if AgentHookCenter.shared.drain() { return resumeFirstCutTurn(network: answer) }
            if let task, let column { note(answer.hold ?? .hooksUnread, of: column, in: task) }
        }
    }

    private func resumeFirstCutTurn(network: NetworkAnswer) {
        let (snapshot, now) = (readsProcesses(), Date().timeIntervalSince1970)
        guard let (task, column) = firstCutTurn(snapshot: snapshot, now: now, network: network), let pty = column.pty else { return }
        if let refusal = pty.startResume(snapshot: snapshot, now: now, byItself: true) {
            return note(.refused(refusal), of: column, in: task)
        }
        typeContinue(into: pty, snapshot: snapshot, byItself: true, for: task.title) { [weak self, weak task, weak column] in
            guard let self, let task, let column else { return }
            Self.cutTurnLog.notice("sent on task=\(task.id.prefix(8), privacy: .public)")
            if task.isResident {
                column.wakeWent(at: now)
                task.wokeAt = AgentWake(at: now, reason: "Its turn was cut").counted(in: task.wokeAt, at: now, timeZone: .current)
                saveState()
            }
            updateSidebar(snapshot: snapshot)
        }
    }

    /// Types `continue` once `PtySession.startResume` allowed it.
    func typeContinue(
        into pty: PtySession, snapshot: ProcessSnapshot, byItself: Bool, for title: String, sent: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        guard let front = pty.foregroundProcess(snapshot: snapshot) else { return }
        typeLine("continue", into: pty, of: front, typedByNirux: byItself, what: "“continue”", for: title) {
            pty.noteResumeTyped(byItself: byItself)
            sent()
        }
    }

    /// The first cut turn Nirux may send on now, `network` nil before it is asked.
    private func firstCutTurn(
        snapshot: ProcessSnapshot, now: TimeInterval, network: NetworkAnswer? = nil
    ) -> (task: WorkspaceState, column: ColumnState)? {
        for task in workspaces where !task.isClosing {
            for column in task.columns where column.pty?.waitsToGoOn == true {
                guard let hold = cutTurnHold(of: column, in: task, snapshot: snapshot, now: now)
                    ?? network.flatMap({ networkHold(of: column, in: task, $0, now: now) }) else { return (task, column) }
                note(hold, of: column, in: task)
                if [.taskStays, .spaceStays, .cutAgain].contains(hold) { column.pty?.leaveCutTurnToUser() }
            }
        }
        return nil
    }

    /// A lost connection waits for a lookup that resolves: a router cut off
    /// from the Internet reads as the proxy that never resolves.
    private func networkHold(of column: ColumnState, in task: WorkspaceState, _ network: NetworkAnswer, now: TimeInterval) -> CutTurnHold? {
        let failure = column.pty?.agentTurnFailure
        if network == .answers, failure?.isCutAgain(sleptAt: sideEffects.sleptAt()) == true { return .cutAgain }
        let goesUnresolved = network == .connected && failure?.cut != .lostConnection
            && cutTurnPace.unresolved >= Self.unresolvedChecksBeforeGoing
        if let hold = network.hold, !goesUnresolved { return hold }
        return isKnownHere(task, now: now) ? nil : .cloudSilent
    }

    private func cutTurnHold(of column: ColumnState, in task: WorkspaceState, snapshot: ProcessSnapshot, now: TimeInterval) -> CutTurnHold? {
        guard sideEffects.isScreenOn() || lostConnectionMayGoInTheDark(column) else { return .screenOff }
        guard !resumingTasks.contains(task.id), cloudMoves[task.id] == nil else { return .taskMoves }
        guard mayGoOnByItself(task) else { return spaceResumesWork(task) ? .taskStays : .spaceStays }
        if let hold = budgetHold(of: task, now: now) { return hold }
        // Offline, Nirux Cloud's silence says nothing of a lost connection: `networkHold` asks last.
        guard column.pty?.agentTurnFailure?.cut == .lostConnection || isKnownHere(task, now: now) else { return .cloudSilent }
        if let hold = column.pty?.cutTurnHold(sleptAt: sideEffects.sleptAt(), snapshot: snapshot, now: now) { return hold }
        // The user's once its end is heard (`agentTurnEnded`).
        return column.agentUUID.map { isTalkTurn(of: task, agentUUID: $0) } == true ? .agentMessage : nil
    }

    /// `log show --predicate 'subsystem == "com.xikimay.nirux" AND category == "cutTurns"'`.
    private static let cutTurnLog = Logger(subsystem: "com.xikimay.nirux", category: "cutTurns")

    /// Logs what holds a cut turn, once for as long as it does, and shows it
    /// (nothing else redraws the row while Nirux is in the background).
    func note(_ hold: CutTurnHold, of column: ColumnState, in task: WorkspaceState) {
        let shown = column.pty?.agentTurnFailure?.holdText
        guard let pty = column.pty, pty.waitsToGoOn, pty.noteCutTurn(heldBy: hold) else { return }
        defer { if pty.agentTurnFailure?.holdText != shown { updateSidebar() } }
        Self.cutTurnLog.notice(
            "held task=\(task.id.prefix(8), privacy: .public) by=\(String(describing: hold), privacy: .public) \(pty.promptFacts(now: Date().timeIntervalSince1970), privacy: .public)"
        )
    }

    /// A screen was on since the Mac last slept: no dark wake.
    private func lostConnectionMayGoInTheDark(_ column: ColumnState) -> Bool {
        column.pty?.agentTurnFailure?.cut == .lostConnection && sideEffects.sleptAt() < cutTurnPace.screenOnAt
    }

    /// Otherwise its cut turns are the user's for good: turning the switch on
    /// days later, or opening an archived task, starts nothing.
    func mayGoOnByItself(_ task: WorkspaceState) -> Bool {
        !task.isInactive && task.cloudTask == nil && spaceResumesWork(task)
            && task.cloudJournal.map { cloudJournalCenter.copies.departed.contains($0.line.key) } != true
    }

    private func spaceResumesWork(_ task: WorkspaceState) -> Bool {
        SpaceDefaultsStore.defaults(forSpace: task.profileID).resumesWorkOnRelaunch
    }

    /// Whether `task`'s session is this Mac's still: from the copy it left on
    /// Nirux Cloud, a machine may have gone on with it while the Mac slept.
    private func isKnownHere(_ task: WorkspaceState, now: TimeInterval) -> Bool {
        guard let journal = task.cloudJournal, journal.copy.oldest != nil else { return true }
        return cloudJournalCenter.copies.heardHere[journal.line.key].map { (0..<Self.heardHereLasts).contains(now - $0) } ?? false
    }

    /// As with a wake, a budget holds until the week's usage is read.
    private func budgetHold(of task: WorkspaceState, now: TimeInterval) -> CutTurnHold? {
        guard usageMonitor?.report != nil else { return task.isResident || taskBudgets[task.profileID] != nil ? .budget : nil }
        guard task.isResident else { return isOverBudget(task) ? .budget : nil }
        return switch wakeHold(of: task, now: now) {
        case .overBudget?: .budget
        case .dailyCap?: .dailyCap
        case .mergeTrain?: .mergeTrain
        case nil: nil
        }
    }
}
