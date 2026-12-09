import AppKit
import os

/// An agent's launch line typed into a column's shell, followed until the
/// shell runs it.
struct ShellLaunch {
    /// What the shell was at when the line went in at its prompt.
    struct Typed {
        /// `PtySession.lastInputAt`: a key after it is the user's.
        let inputAt: TimeInterval
        /// `PtySession.shellChildrenTime`: a program the line ran adds to it.
        let childrenTime: UInt64
    }

    let command: String
    let shellGeneration: Int
    let requestedAt: TimeInterval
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
    /// short enough for line mode. A line typed at the prompt that the shell
    /// doesn't run within `patience`, nor the user takes over, is run as the
    /// command of a new shell, as Resume with… does.
    func launchInShell(_ command: String, patience: TimeInterval = shellLaunchPatience, now: TimeInterval) {
        shellLaunch = ShellLaunch(
            command: command, shellGeneration: shellGeneration, requestedAt: now, patience: patience, deadline: now + patience
        )
        followShellLaunch(requestedAt: now)
    }

    private func followShellLaunch(requestedAt: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.advanceShellLaunch(requestedAt: requestedAt, now: Date().timeIntervalSince1970)
        }
    }

    private func advanceShellLaunch(requestedAt: TimeInterval, now: TimeInterval) {
        guard var launch = shellLaunch, launch.requestedAt == requestedAt else { return }
        shellLaunch = nil
        guard launch.shellGeneration == shellGeneration, !isClosing, !isRestartingShell, let pty, !pty.hasExited else { return }
        if let typed = launch.typed {
            if !pty.shellIsInFront || pty.shellChildrenTime != typed.childrenTime { return Self.launchLog.info("launch ran") }
            if pty.lastInputAt > typed.inputAt { return Self.launchLog.info("launch left to the user's keys") }
            guard now < launch.deadline else {
                Self.launchLog.notice("launch didn't run: starting it as the shell's command")
                return restartTerminal(running: launch.command) { _ in true }
            }
        } else if pty.shellReadsLine, let childrenTime = pty.shellChildrenTime {
            pty.sendShellLaunchCommand(launch.command)
            launch.typed = ShellLaunch.Typed(inputAt: pty.lastInputAt, childrenTime: childrenTime)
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
        followShellLaunch(requestedAt: requestedAt)
    }
}
