import AppKit
import NiruxCore

// MARK: - Turns the Mac's sleep cut

/// The pace of `resumeSleepCuts`.
struct SleepCutPace {
    var askedAt: TimeInterval = 0
    var isAsking = false
    /// Checks in a row on a network that didn't resolve Claude's API: behind
    /// a proxy that resolves names itself, it never does.
    var unresolved = 0
}

enum NetworkAnswer {
    case offline, connected
    /// Connected, and Claude's API resolves.
    case answers
}

extension NiruxShellView {
    /// Between two agents sent on: after a wake, they don't all call Claude
    /// at the same second.
    static let sleepCutSpacing: TimeInterval = 5
    static let unresolvedChecksBeforeGoing = 3
    private static let unresolvedChecksLast: TimeInterval = 120
    /// The server is asked every few seconds.
    private static let heardHereLasts: TimeInterval = 30

    /// Sends on, one at a time, the agents whose turn the Mac's sleep cut, as
    /// Resume does, in the spaces whose "Resume work after a relaunch" is on:
    /// once a screen is on and the network answers.
    func resumeSleepCuts(snapshot: ProcessSnapshot, now: TimeInterval = Date().timeIntervalSince1970) {
        let sinceAsked = now - sleepCutPace.askedAt
        guard !sleepCutPace.isAsking, !(0..<Self.sleepCutSpacing).contains(sinceAsked) else { return }
        guard sideEffects.isScreenOn(), firstSleepCut(snapshot: snapshot, now: now) != nil else { return sleepCutPace.unresolved = 0 }
        // The Mac slept again: the checks before it say nothing of this network.
        if !(0..<Self.unresolvedChecksLast).contains(sinceAsked) { sleepCutPace.unresolved = 0 }
        (sleepCutPace.askedAt, sleepCutPace.isAsking) = (now, true)
        Task { [weak self] in
            let answer = await self?.sideEffects.askNetwork()
            self?.sleepCutPace.isAsking = false
            if let answer { self?.resumeFirstSleepCut(on: answer) }
        }
    }

    private func resumeFirstSleepCut(on network: NetworkAnswer) {
        sleepCutPace.unresolved = network == .connected ? sleepCutPace.unresolved + 1 : 0
        guard network == .answers || sleepCutPace.unresolved >= Self.unresolvedChecksBeforeGoing else { return }
        // The hooks, the user or the lid may have moved meanwhile.
        guard AgentHookCenter.shared.drain(), sideEffects.isScreenOn() else { return }
        let (snapshot, now) = (readsProcesses(), Date().timeIntervalSince1970)
        guard let (task, pty) = firstSleepCut(snapshot: snapshot, now: now),
              pty.resumeFailedTurn(snapshot: snapshot, now: now, byItself: true) == nil else { return }
        if task.isResident {
            task.wokeAt = AgentWake(at: now, reason: "The Mac slept").counted(in: task.wokeAt, at: now, timeZone: .current)
            saveState()
        }
        updateSidebar(snapshot: snapshot)
    }

    /// The first cut turn Nirux may send on now.
    private func firstSleepCut(snapshot: ProcessSnapshot, now: TimeInterval) -> (task: WorkspaceState, pty: PtySession)? {
        for task in workspaces {
            let cut = task.columns.compactMap(\.pty).filter(\.waitsAfterSleep)
            guard !cut.isEmpty, !task.isClosing, !resumingTasks.contains(task.id), cloudMoves[task.id] == nil else { continue }
            guard mayGoOnByItself(task) else {
                cut.forEach { $0.leaveSleepCutToUser() }
                continue
            }
            guard !isHeld(task, now: now), isKnownHere(task, now: now) else { continue }
            if let pty = cut.first(where: { $0.goesOnAfterSleep(snapshot: snapshot, now: now) }) { return (task, pty) }
        }
        return nil
    }

    /// Otherwise its cut turns are the user's for good: turning the switch on
    /// days later, or opening an archived task, starts nothing.
    private func mayGoOnByItself(_ task: WorkspaceState) -> Bool {
        !task.isInactive && task.cloudTask == nil && SpaceDefaultsStore.defaults(forSpace: task.profileID).resumesWorkOnRelaunch
            && task.cloudJournal.map { cloudJournalCenter.copies.departed.contains($0.line.key) } != true
    }

    /// Whether `task`'s session is this Mac's still: from the copy it left on
    /// Nirux Cloud, a machine may have gone on with it while the Mac slept.
    private func isKnownHere(_ task: WorkspaceState, now: TimeInterval) -> Bool {
        guard let journal = task.cloudJournal, journal.copy.oldest != nil else { return true }
        return cloudJournalCenter.copies.heardHere[journal.line.key].map { (0..<Self.heardHereLasts).contains(now - $0) } ?? false
    }

    /// As with a wake, a budget holds until the week's usage is read.
    private func isHeld(_ task: WorkspaceState, now: TimeInterval) -> Bool {
        guard usageMonitor?.report != nil else { return task.isResident || taskBudgets[task.profileID] != nil }
        return task.isResident ? wakeHold(of: task, now: now) != nil : isOverBudget(task)
    }
}
