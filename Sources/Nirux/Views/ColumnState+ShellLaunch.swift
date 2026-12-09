import AppKit
import os

/// An agent started as the command of its column's shell
/// (`ColumnState.runAsShellCommand`), followed until it runs.
struct ShellLaunch {
    let id = UUID()
    let command: String
    let agent: CodingAgent
    let shellGeneration: Int
    /// The shell went on to its own prompt without the agent: it didn't
    /// start, or ended at once. The row says so, with Start again.
    var didNotStart = false
}

extension ColumnState {
    static let launchLog = Logger(subsystem: "com.xikimay.nirux", category: "launch")

    /// Runs `command` as this column's shell's command and follows `agent`,
    /// the agent it starts, until its process runs. Nil: a command that
    /// starts none (an installer, a setup script).
    func launch(_ command: String, agent: CodingAgent?) {
        runAsShellCommand(command)
        shellLaunch = agent.map { ShellLaunch(command: command, agent: $0, shellGeneration: shellGeneration) }
        if let shellLaunch { followShellLaunch(shellLaunch) }
    }

    private func followShellLaunch(_ launch: ShellLaunch) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.checkShellLaunch(launch.id) }
    }

    private func checkShellLaunch(_ id: UUID) {
        guard let launch = shellLaunch, launch.id == id else { return }
        guard launch.shellGeneration == shellGeneration, !isClosing, let pty else {
            shellLaunch = nil
            return Self.launchLog.notice("launch ended with its terminal")
        }
        guard !isRestartingShell, let shellPID = pty.shellPID else { return followShellLaunch(launch) }
        guard !pty.hasExited else {
            shellLaunch = nil
            return Self.launchLog.notice("launch ended with its terminal")
        }
        if pty.runningAgent(snapshot: ProcessSnapshot()) != nil {
            shellLaunch = nil
            return Self.launchLog.notice("launch ran")
        }
        // `<command>; exec $SHELL -i -l`: past the command, the shell runs without -c.
        let arguments = ProcessSnapshot.arguments(of: shellPID, maxArgs: 8)
        guard arguments.isEmpty || arguments.contains("-c") else {
            shellLaunch?.didNotStart = true
            return Self.launchLog.notice("launch didn't start: its shell is at its own prompt")
        }
        followShellLaunch(launch)
    }
}
