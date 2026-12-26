import AppKit
import NiruxCore

// MARK: - Turns the Mac's sleep cut

/// The pace of `resumeSleepCuts`.
struct SleepCutPace {
    var askedAt: TimeInterval = 0
    var isAsking = false
}

extension NiruxShellView {
    /// Between two agents sent on: after a wake, they don't all call Claude
    /// at the same second.
    static let sleepCutSpacing: TimeInterval = 5

    /// Sends on, one at a time, the agents whose turn the Mac's sleep cut, as
    /// Resume does, in the spaces whose "Resume work after a relaunch" is on:
    /// once a screen is on and the network answers.
    func resumeSleepCuts(snapshot: ProcessSnapshot, now: TimeInterval = Date().timeIntervalSince1970) {
        guard !sleepCutPace.isAsking, !(0..<Self.sleepCutSpacing).contains(now - sleepCutPace.askedAt),
              nextSleepCut(snapshot: snapshot, now: now) != nil else { return }
        sleepCutPace = SleepCutPace(askedAt: now, isAsking: true)
        sideEffects.askNetwork { [weak self] answers in
            guard let self else { return }
            sleepCutPace.isAsking = false
            guard answers, AgentHookCenter.shared.drain() else { return }
            let (snapshot, now) = (readsProcesses(), Date().timeIntervalSince1970)
            guard let (task, pty) = nextSleepCut(snapshot: snapshot, now: now), pty.resumeFailedTurn(snapshot: snapshot, now: now) == nil else { return }
            if task.isResident {
                task.wokeAt = AgentWake(at: now, reason: "The Mac slept").counted(in: task.wokeAt, at: now, timeZone: .current)
                saveState()
            }
            updateSidebar(snapshot: snapshot)
        }
    }

    private func nextSleepCut(snapshot: ProcessSnapshot, now: TimeInterval) -> (task: WorkspaceState, pty: PtySession)? {
        guard sideEffects.isScreenOn() else { return nil }
        for task in workspaces {
            let cut = task.columns.lazy.filter { !$0.isClosing }.compactMap(\.pty).first { $0.goesOnAfterSleep(snapshot: snapshot, now: now) }
            if let cut, goesOnByItself(task, now: now) { return (task, cut) }
        }
        return nil
    }

    /// Whether `task`'s space and budget let Nirux send its cut turn on. As
    /// with a wake, a budget holds until the week's usage is read.
    private func goesOnByItself(_ task: WorkspaceState, now: TimeInterval) -> Bool {
        guard !task.isClosing, !task.isInactive, !resumingTasks.contains(task.id), !cloudHolds(task),
              SpaceDefaultsStore.defaults(forSpace: task.profileID).resumesWorkOnRelaunch else { return false }
        guard usageMonitor?.report != nil else { return !task.isResident && taskBudgets[task.profileID] == nil }
        return task.isResident ? wakeHold(of: task, now: now) == nil : !isOverBudget(task)
    }
}
