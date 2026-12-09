import AppKit
import os

/// An agent's launch line typed into a column's shell, followed until the
/// shell runs it.
struct ShellLaunch {
    let command: String
    let shellGeneration: Int
    /// How long each step may take: reaching the line editor, then running the line.
    let patience: TimeInterval
    var deadline: TimeInterval
    /// `PtySession.lastInputAt` as Nirux last left it: a key after it is the user's.
    var inputAt: TimeInterval
    var isTyped = false
}

extension ColumnState {
    static let shellLaunchPatience: TimeInterval = 10
    static let launchLog = Logger(subsystem: "com.xikimay.nirux", category: "launch")

    /// Types `command` into this column's shell once its line editor reads
    /// keys (`PtySession.shellReadsLine`). A shell that doesn't reach it, or
    /// doesn't run the line, within `patience` is started again running
    /// `command` itself, as Resume with… does. Keys the user types meanwhile
    /// leave it to them.
    func launchInShell(_ command: String, patience: TimeInterval = shellLaunchPatience, now: TimeInterval) {
        shellLaunch = ShellLaunch(
            command: command, shellGeneration: shellGeneration, patience: patience, deadline: now + patience,
            inputAt: pty?.lastInputAt ?? 0
        )
        followShellLaunch()
    }

    private func followShellLaunch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.advanceShellLaunch(now: Date().timeIntervalSince1970)
        }
    }

    private func advanceShellLaunch(now: TimeInterval) {
        guard var launch = shellLaunch else { return }
        shellLaunch = nil
        guard launch.shellGeneration == shellGeneration, !isClosing, !isRestartingShell, let pty, !pty.hasExited else { return }
        guard pty.lastInputAt <= launch.inputAt else { return Self.launchLog.info("launch left to the user's keys") }
        if launch.isTyped {
            if !pty.shellIsInFront { return Self.launchLog.info("launch ran") }
        } else if pty.shellReadsLine {
            pty.sendShellLaunchCommand(launch.command)
            launch.isTyped = true
            launch.inputAt = pty.lastInputAt
            launch.deadline = now + launch.patience
        }
        guard now < launch.deadline else {
            Self.launchLog.notice("launch \(launch.isTyped ? "didn't run" : "found no prompt", privacy: .public): starting it as the shell's command")
            return restartTerminal(running: launch.command) { _ in true }
        }
        shellLaunch = launch
        followShellLaunch()
    }
}
