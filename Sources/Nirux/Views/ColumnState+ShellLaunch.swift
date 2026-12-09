import AppKit
import os

/// An agent's launch line typed into a column's shell, followed until the
/// shell runs it.
struct ShellLaunch {
    /// What the shell was at when the line went in at its prompt.
    struct Typed {
        /// `PtySession.lastInputAt`: a key after it is the user's.
        let inputAt: TimeInterval
        /// `PtySession.shellTimes.children`: a program the shell ran since adds
        /// to it, the line's or its prompt's own worker.
        let childrenTime: UInt64
        /// `PtySession.shellTimes.own` at the last look: grown, the shell still works on the line.
        var shellTime: UInt64
    }

    let id = UUID()
    let command: String
    let shellGeneration: Int
    let patience: TimeInterval
    var deadline: TimeInterval
    var typed: Typed?
    var toldLate = false
}

extension ColumnState {
    static let shellLaunchPatience: TimeInterval = 5
    static let launchLog = Logger(subsystem: "com.xikimay.nirux", category: "launch")

    /// Types `command` into this column's shell once its line editor reads
    /// keys (`PtySession.shellReadsLine`). Past `patience` with no prompt,
    /// it goes to whatever is in front if it arrives whole there: a program
    /// reading keys as typed (tmux, started by the shell's startup), or a line
    /// short enough for line mode; else it waits for the prompt, looking once
    /// a second. A line typed at the prompt that the shell doesn't run within
    /// `patience`, nor the user takes over, is run as the command of a new
    /// shell, as Resume with… does, when nothing else runs in it. Patience
    /// counts from the shell's start; `now` is `ProcessInfo.systemUptime`.
    func launchInShell(_ command: String, patience: TimeInterval = shellLaunchPatience, now: TimeInterval) {
        if shellLaunch != nil { Self.launchLog.notice("launch replaced before it ran") }
        let launch = ShellLaunch(command: command, shellGeneration: shellGeneration, patience: patience, deadline: now + patience)
        shellLaunch = launch
        followShellLaunch(launch)
    }

    private func followShellLaunch(_ launch: ShellLaunch) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (launch.toldLate ? 1 : 0.05)) { [weak self] in
            self?.advanceShellLaunch(launch.id, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    private func advanceShellLaunch(_ id: UUID, now: TimeInterval) {
        guard var launch = shellLaunch, launch.id == id else { return }
        shellLaunch = nil
        guard launch.shellGeneration == shellGeneration, !isClosing, !isRestartingShell, let pty, !pty.hasExited else { return }
        if pty.shellPID == nil {
            launch.deadline = now + launch.patience
        } else if var typed = launch.typed {
            let times = pty.shellTimes
            if !pty.shellIsInFront || times?.children != typed.childrenTime { return Self.launchLog.info("launch ran") }
            if pty.lastInputAt > typed.inputAt { return Self.launchLog.info("launch left to the user's keys") }
            let works = times?.own != typed.shellTime
            typed.shellTime = times?.own ?? 0
            launch.typed = typed
            guard now < launch.deadline || works else {
                let beside = pty.shellPID.map { pid in ProcessSnapshot().tree(of: pid).filter { $0.process.pid != pid }.map(\.name) } ?? []
                guard beside.isEmpty else {
                    return Self.launchLog.notice("launch didn't run, left to the user: \(beside, privacy: .public) run in its shell")
                }
                Self.launchLog.notice("launch didn't run: starting it as the shell's command")
                return restartTerminal(running: launch.command) { remaining in
                    if !remaining.isEmpty { Self.launchLog.notice("launch not restarted: \(remaining, privacy: .public) outlived the shell") }
                    return true
                }
            }
        } else if pty.shellReadsLine, let times = pty.shellTimes {
            pty.sendShellLaunchCommand(launch.command)
            launch.typed = ShellLaunch.Typed(inputAt: pty.lastInputAt, childrenTime: times.children, shellTime: times.own)
            launch.deadline = now + launch.patience
        } else if now >= launch.deadline {
            if pty.readsKeysAsTyped || launch.command.utf8.count < PtySession.inputQueueBytes {
                pty.sendShellLaunchCommand(launch.command)
                return Self.launchLog.notice("launch typed with no prompt after \(launch.patience, privacy: .public) s")
            }
            if !launch.toldLate { Self.launchLog.notice("launch waits: no prompt after \(launch.patience, privacy: .public) s") }
            launch.toldLate = true
        }
        shellLaunch = launch
        followShellLaunch(launch)
    }
}
