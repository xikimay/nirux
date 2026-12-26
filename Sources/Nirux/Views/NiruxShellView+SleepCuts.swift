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

    /// Sends on, one at a time, the agents whose turn the Mac's sleep cut, as
    /// Resume does, in the spaces whose "Resume work after a relaunch" is on:
    /// once a screen is on and the network answers.
    func resumeSleepCuts(snapshot: ProcessSnapshot, now: TimeInterval = Date().timeIntervalSince1970) {
        guard sideEffects.isScreenOn(), !sleepCutPace.isAsking, !(0..<Self.sleepCutSpacing).contains(now - sleepCutPace.askedAt) else { return }
        guard !sleepCuts(snapshot: snapshot, now: now).isEmpty else { return sleepCutPace.unresolved = 0 }
        (sleepCutPace.askedAt, sleepCutPace.isAsking) = (now, true)
        Task { [weak self] in
            await self?.resumeFirstSleepCut()
            self?.sleepCutPace.isAsking = false
        }
    }

    private func resumeFirstSleepCut() async {
        switch await sideEffects.askNetwork() {
        case .offline: return
        case .connected:
            sleepCutPace.unresolved += 1
            guard sleepCutPace.unresolved >= Self.unresolvedChecksBeforeGoing else { return }
        case .answers: sleepCutPace.unresolved = 0
        }
        for (task, pty) in sleepCuts(snapshot: readsProcesses(), now: Date().timeIntervalSince1970) {
            guard await sessionStayed(task) else { continue }
            // The hooks, the user or the lid may have moved meanwhile.
            guard AgentHookCenter.shared.drain(), sideEffects.isScreenOn() else { return }
            let (snapshot, now) = (readsProcesses(), Date().timeIntervalSince1970)
            guard sleepCuts(snapshot: snapshot, now: now).contains(where: { $0.pty === pty }),
                  pty.resumeFailedTurn(snapshot: snapshot, now: now, byItself: true) == nil else { continue }
            if task.isResident {
                task.wokeAt = AgentWake(at: now, reason: "The Mac slept").counted(in: task.wokeAt, at: now, timeZone: .current)
                saveState()
            }
            return updateSidebar(snapshot: snapshot)
        }
    }

    /// The cut turns Nirux may send on now. One its space or its task doesn't
    /// let go on stays the user's: turning the switch on days later, or
    /// opening an archived task, starts nothing.
    private func sleepCuts(snapshot: ProcessSnapshot, now: TimeInterval) -> [(task: WorkspaceState, pty: PtySession)] {
        workspaces.flatMap { task -> [(task: WorkspaceState, pty: PtySession)] in
            let cut = task.columns.compactMap(\.pty).filter(\.waitsAfterSleep)
            guard !cut.isEmpty, !resumingTasks.contains(task.id) else { return [] }
            guard !task.isClosing, !task.isInactive, !cloudHolds(task),
                  SpaceDefaultsStore.defaults(forSpace: task.profileID).resumesWorkOnRelaunch else {
                cut.forEach { $0.leaveSleepCutToUser() }
                return []
            }
            return isHeld(task, now: now) ? [] : cut.filter { $0.goesOnAfterSleep(snapshot: snapshot, now: now) }.map { (task, $0) }
        }
    }

    /// As with a wake, a budget holds until the week's usage is read.
    private func isHeld(_ task: WorkspaceState, now: TimeInterval) -> Bool {
        guard usageMonitor?.report != nil else { return task.isResident || taskBudgets[task.profileID] != nil }
        return task.isResident ? wakeHold(of: task, now: now) != nil : isOverBudget(task)
    }

    /// Whether `task`'s session is still this Mac's: from the copy it left on
    /// Nirux Cloud, a machine may have gone on with it while the Mac slept.
    private func sessionStayed(_ task: WorkspaceState) async -> Bool {
        guard let journal = task.cloudJournal, journal.copy.oldest != nil, let id = journal.line.taskID else { return true }
        let key = journal.line.key
        guard !cloudJournalCenter.copies.departed.contains(key), let client = try? cloudClient(for: journal.server) else { return false }
        do {
            guard try await client.directMail(id, line: key, offering: nil).copy?.hasLeft(after: journal.copy.number) != true else {
                hearDeparture(of: key)
                return false
            }
            return true
        } catch NiruxCloudClient.Failure.answered(status: 404, _?) {
            // The server forgot the task, its copy too.
            return true
        } catch {
            return false
        }
    }
}
