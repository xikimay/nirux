import AppKit
import os

/// An agent started as the command of its column's shell
/// (`ColumnState.runAsShellCommand`), followed until it runs.
struct ShellLaunch {
    /// Past it, a launch still in its shell's startup files says so.
    static let startupDeadline: TimeInterval = 15
    /// An agent alive this long ran: one that ends sooner (a bad flag, a
    /// crash, a completion script of the startup files) didn't.
    static let ranAfter: TimeInterval = 3

    let id = UUID()
    let command: String
    /// The setup script run before the agent; Start again leaves it out
    /// once it began.
    let setup: String?
    let agent: CodingAgent
    let shellGeneration: Int
    let startedAt = ProcessInfo.processInfo.systemUptime
    let startupDeadline: TimeInterval
    /// Written as the command begins, past the shell's startup files.
    let commandBegan: URL
    var reachedCommand = false
    /// Since when (system uptime) an agent runs there, without a break.
    var agentSince: TimeInterval?
    /// The shell went on to its own prompt, or its terminal ended, without
    /// the agent. The row says so, with Start again, until an agent runs there.
    var didNotStart = false
    var alerted = false
    var onFailure: (@MainActor () -> Void)?

    /// Still in the shell's startup files past the deadline: a question
    /// there, a passphrase, `tmux attach`.
    var waitsOnStartup: Bool {
        !reachedCommand && !didNotStart && agentSince == nil
            && ProcessInfo.processInfo.systemUptime - startedAt >= startupDeadline
    }

    /// What its row says, if anything.
    var stuckState: SidebarStuckState? {
        if didNotStart { return .didNotStart(agent: agent) }
        return waitsOnStartup ? .waitsOnStartup(agent: agent) : nil
    }

    /// The setup script for a launch once more.
    var setupAgain: String? { reachedCommand ? nil : setup }
}

extension ColumnState {
    static let launchLog = Logger(subsystem: "com.xikimay.nirux", category: "launch")

    /// Runs `setup` then `command` as this column's shell's command and
    /// follows `agent`, the agent it starts, until its process runs. Nil:
    /// a command that starts none (an installer, a setup script).
    func launch(
        _ command: String, agent: CodingAgent?, setup: String? = nil,
        waitingFor jobs: RestartJobs = .allDescendants, startupDeadline: TimeInterval = ShellLaunch.startupDeadline
    ) {
        guard let agent else {
            endShellLaunch(nil)
            return runAsShellCommand([setup, command].compactMap { $0 }.joined(separator: "; "), waitingFor: jobs)
        }
        startTrackedLaunch(command, agent: agent, setup: setup, startupDeadline: startupDeadline) {
            runAsShellCommand($0, waitingFor: jobs)
        }
    }

    func startTrackedLaunch(
        _ command: String, agent: CodingAgent, setup: String? = nil, startupDeadline: TimeInterval = ShellLaunch.startupDeadline,
        onFailure: (@MainActor () -> Void)? = nil, start: (String) -> Void
    ) {
        endShellLaunch(nil)
        let commands = [setup, command].compactMap { $0 }.joined(separator: "; ")
        let commandBegan = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-launch-\(UUID().uuidString)")
        start("true > " + NiruxShellView.shellQuotedArgument(commandBegan.path) + "; " + commands)
        let launch = ShellLaunch(
            command: command, setup: setup, agent: agent, shellGeneration: shellGeneration,
            startupDeadline: startupDeadline, commandBegan: commandBegan, onFailure: onFailure
        )
        shellLaunch = launch
        followShellLaunch(launch)
    }

    /// A launch that didn't start, not alerted yet: alerted now.
    func takeLaunchAlert() -> Bool {
        guard shellLaunch?.didNotStart == true, shellLaunch?.alerted == false else { return false }
        shellLaunch?.alerted = true
        return true
    }

    /// Four times a second, then once a second past its first seconds: a
    /// startup can wait long on the user.
    private func followShellLaunch(_ launch: ShellLaunch) {
        let delay = ProcessInfo.processInfo.systemUptime - launch.startedAt < 5 ? 0.25 : 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkShellLaunch(launch.id) }
    }

    private func checkShellLaunch(_ id: UUID) {
        guard let launch = shellLaunch, launch.id == id else { return }
        guard launch.shellGeneration == shellGeneration, !isClosing, let pty else {
            return endShellLaunch("launch ended with its terminal")
        }
        guard !isRestartingShell else { return followShellLaunch(launch) }
        if !launch.reachedCommand, FileManager.default.fileExists(atPath: launch.commandBegan.path) {
            try? FileManager.default.removeItem(at: launch.commandBegan)
            shellLaunch?.reachedCommand = true
        }
        if pty.hasExited {
            markDidNotStart("its terminal ended")
            return followShellLaunch(launch)
        }
        guard let shellPID = pty.shellPID else { return followShellLaunch(launch) }
        let snapshot = readsProcesses()
        guard snapshot.hasExecuted(shellPID) else { return followShellLaunch(launch) }
        let now = ProcessInfo.processInfo.systemUptime
        if pty.runningAgent(snapshot: snapshot) != nil {
            if launch.onFailure != nil, let foreground = pty.foregroundProcess(snapshot: snapshot),
               foreground.interactiveAgent == launch.agent,
               claudeHooksFired(by: foreground.instance) || pty.programStatus(of: foreground) != nil {
                return endShellLaunch("agent reported its session")
            }
            let since = launch.agentSince ?? now
            guard now - since < ShellLaunch.ranAfter else { return endShellLaunch("launch ran") }
            shellLaunch?.agentSince = since
        } else {
            shellLaunch?.agentSince = nil
            // `<command>; exec $SHELL -i -l`: past the command, the shell runs without -c.
            let arguments = snapshot.resolvedArguments(of: shellPID, maxArgs: 8)
            if !arguments.isEmpty, !arguments.contains("-c") { markDidNotStart("its shell is at its own prompt") }
        }
        followShellLaunch(launch)
    }

    func markDidNotStart(_ why: String) {
        guard shellLaunch?.didNotStart == false else { return }
        if let onFailure = shellLaunch?.onFailure {
            endShellLaunch(why)
            onFailure()
            return
        }
        shellLaunch?.didNotStart = true
        Self.launchLog.notice("launch didn't start: \(why, privacy: .public)")
    }

    private func endShellLaunch(_ outcome: String?) {
        guard let launch = shellLaunch else { return }
        try? FileManager.default.removeItem(at: launch.commandBegan)
        shellLaunch = nil
        if let outcome { Self.launchLog.notice("\(outcome, privacy: .public)") }
    }
}
