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
    /// With no prompt by then, the launch runs as the command of a new shell.
    var lastChance: TimeInterval
    var typed: Typed?
    var toldLate = false
}

extension ColumnState {
    static let shellLaunchPatience: TimeInterval = 5
    /// Programs that pass the keys they read as typed to a shell of their own.
    static let multiplexers: Set<String> = ["tmux", "screen", "zellij"]
    static let launchLog = Logger(subsystem: "com.xikimay.nirux", category: "launch")

    /// Types `command` into this column's shell once its line editor reads
    /// keys (`PtySession.shellReadsLine`). Past `patience` with no prompt,
    /// it goes to a multiplexer the startup left in front, or to the shell
    /// reading in line mode if short enough to arrive whole; else it waits for
    /// the prompt, looking once a second, up to 12 times `patience`. A line
    /// that never went in, or that the shell doesn't run within `patience`
    /// and the user doesn't take over, is run as the command of a new shell,
    /// as Resume with… does. Patience counts from the shell's start; `now` is
    /// `ProcessInfo.systemUptime`.
    func launchInShell(_ command: String, patience: TimeInterval = shellLaunchPatience, now: TimeInterval) {
        if shellLaunch != nil { Self.launchLog.notice("launch replaced before it ran") }
        let launch = ShellLaunch(
            command: command, shellGeneration: shellGeneration, patience: patience, deadline: now + patience, lastChance: now + 12 * patience
        )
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
            launch.lastChance = now + 12 * launch.patience
        } else if var typed = launch.typed {
            let times = pty.shellTimes
            if !pty.shellIsInFront || times?.children != typed.childrenTime { return Self.launchLog.info("launch ran") }
            if pty.lastInputAt > typed.inputAt { return Self.launchLog.info("launch left to the user's keys") }
            let works = times?.own != typed.shellTime
            typed.shellTime = times?.own ?? 0
            launch.typed = typed
            guard now < launch.deadline || works else {
                Self.launchLog.notice("launch didn't run: starting it as the shell's command")
                return runInNewShell(launch.command)
            }
        } else if pty.shellReadsLine, let times = pty.shellTimes {
            pty.sendShellLaunchCommand(launch.command)
            launch.typed = ShellLaunch.Typed(inputAt: pty.lastInputAt, childrenTime: times.children, shellTime: times.own)
            launch.deadline = now + launch.patience
        } else if now >= launch.lastChance {
            Self.launchLog.notice("launch found no prompt: starting it as the shell's command")
            return runInNewShell(launch.command)
        } else if now >= launch.deadline {
            let multiplexer = pty.readsKeysAsTyped && pty.frontProgram.map(Self.multiplexers.contains) == true
            if multiplexer || (pty.shellIsInFront && launch.command.utf8.count < PtySession.inputQueueBytes) {
                pty.sendShellLaunchCommand(launch.command)
                return Self.launchLog.notice("launch typed with no prompt after \(launch.patience, privacy: .public) s")
            }
            if !launch.toldLate { Self.launchLog.notice("launch waits: no prompt after \(launch.patience, privacy: .public) s") }
            launch.toldLate = true
        }
        shellLaunch = launch
        followShellLaunch(launch)
    }

    /// A job that outlives the hang-up leaves the terminal ended, its overlay saying so.
    private func runInNewShell(_ command: String) {
        restartTerminal(running: command) { remaining in
            if !remaining.isEmpty { Self.launchLog.notice("launch not started: \(remaining, privacy: .public) outlived the shell") }
            return true
        }
    }
}
