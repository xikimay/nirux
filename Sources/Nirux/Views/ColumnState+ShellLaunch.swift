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
    let sessionID: String?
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
    /// Why the shell went on without the agent. The row says so, with Start
    /// again, until an agent runs there.
    var notStarted: NotStarted?
    var didNotStart: Bool { notStarted != nil }
    var alerted = false

    enum NotStarted: String {
        case terminalEnded = "its terminal ended"
        case shellEnded = "its shell ended"
        case backAtPrompt = "its shell went back to its own prompt"
    }

    /// What the Lead that started its task hears (`MissionEvent.Kind.didNotStart`).
    var notStartedNotice: String? {
        notStarted.map { "\(agent.rawValue) didn't start: \($0.rawValue)" }
    }

    /// Still in the shell's startup files past the deadline: a question
    /// there, a passphrase, `tmux attach`.
    func waitsOnStartup(at now: TimeInterval) -> Bool {
        !reachedCommand && !didNotStart && agentSince == nil
            && now - startedAt >= startupDeadline
    }

    /// What its row says, if anything.
    var stuckState: SidebarStuckState? {
        if didNotStart { return .didNotStart(agent: agent) }
        return waitsOnStartup(at: ProcessInfo.processInfo.systemUptime) ? .waitsOnStartup(agent: agent) : nil
    }

    /// The setup script for a launch once more.
    var setupAgain: String? { reachedCommand ? nil : setup }
}

extension ColumnState {
    static let launchLog = Logger(subsystem: "com.xikimay.nirux", category: "launch")

    /// Launched here, and not running yet.
    var startingAgent: CodingAgent? { shellLaunch.flatMap { $0.didNotStart ? nil : $0.agent } }

    /// Runs `setup` then `command` as this column's shell's command and
    /// follows `agent`, the agent it starts, until its process runs. Nil:
    /// a command that starts none (an installer, a setup script).
    func launch(
        _ command: String, agent: CodingAgent?, sessionID: String? = nil, setup: String? = nil,
        waitingFor jobs: RestartJobs = .allDescendants, startupDeadline: TimeInterval = ShellLaunch.startupDeadline
    ) {
        endShellLaunch(nil)
        let commands = [setup, command].compactMap { $0 }.joined(separator: "; ")
        guard let agent else { return runAsShellCommand(commands, waitingFor: jobs) }
        let commandBegan = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-launch-\(UUID().uuidString)")
        runAsShellCommand("true > " + commandBegan.path.shellQuoted + "; " + commands, waitingFor: jobs)
        let launch = ShellLaunch(
            command: command, sessionID: sessionID, setup: setup, agent: agent, shellGeneration: shellGeneration,
            startupDeadline: startupDeadline, commandBegan: commandBegan
        )
        shellLaunch = launch
        followShellLaunch(launch)
    }

    /// Follows `agent`, which `command` starts in the shell a restart (`restartTerminal`) gave this column.
    func follow(_ agent: CodingAgent, startedBy command: String, sessionID: String) {
        endShellLaunch(nil)
        let launch = ShellLaunch(
            command: command, sessionID: sessionID, setup: nil, agent: agent, shellGeneration: shellGeneration,
            startupDeadline: ShellLaunch.startupDeadline,
            commandBegan: FileManager.default.temporaryDirectory.appendingPathComponent("nirux-launch-\(UUID().uuidString)")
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
        guard let launch = shellLaunch, launch.id == id, !launch.didNotStart else { return }
        guard launch.shellGeneration == shellGeneration, !isClosing, let pty, !pty.isClosed else {
            return endShellLaunch("launch ended with its terminal")
        }
        guard !isRestartingShell else { return followShellLaunch(launch) }
        noteCommandBegan()
        if pty.hasExited {
            return markDidNotStart(.terminalEnded)
        }
        guard let shellPID = pty.shellPID else { return followShellLaunch(launch) }
        let snapshot = readsProcesses()
        guard snapshot.hasExecuted(shellPID) else { return followShellLaunch(launch) }
        let now = ProcessInfo.processInfo.systemUptime
        if pty.runningAgent(snapshot: snapshot) != nil {
            noteLaunchedAgentRunning(at: now)
            guard shellLaunch != nil else { return }
        } else {
            shellLaunch?.agentSince = nil
            // `<command>; exec $SHELL -i -l`: past the command, the shell runs without -c.
            let arguments = snapshot.resolvedArguments(of: shellPID, maxArgs: 8)
            if !arguments.isEmpty, !arguments.contains("-c") { return markDidNotStart(.backAtPrompt) }
        }
        followShellLaunch(launch)
    }

    /// A failed launch uses the sidebar’s shared process snapshot to recognize a manual start.
    func refreshFailedLaunch(snapshot: ProcessSnapshot, now: TimeInterval) {
        guard let launch = shellLaunch, launch.didNotStart else { return }
        guard launch.shellGeneration == shellGeneration, !isClosing else { return endShellLaunch("launch ended with its terminal") }
        if pty?.runningAgent(snapshot: snapshot) != nil {
            noteLaunchedAgentRunning(at: now)
        } else {
            shellLaunch?.agentSince = nil
        }
    }

    private func noteLaunchedAgentRunning(at now: TimeInterval) {
        let since = shellLaunch?.agentSince ?? now
        guard now - since < ShellLaunch.ranAfter else { return endShellLaunch("launch ran") }
        shellLaunch?.agentSince = since
    }

    private func noteCommandBegan() {
        guard let launch = shellLaunch, !launch.reachedCommand,
              FileManager.default.fileExists(atPath: launch.commandBegan.path) else { return }
        try? FileManager.default.removeItem(at: launch.commandBegan)
        shellLaunch?.reachedCommand = true
    }

    func markDidNotStart(_ why: ShellLaunch.NotStarted) {
        guard shellLaunch?.didNotStart == false else { return }
        // A short command begins and ends between two checks.
        noteCommandBegan()
        shellLaunch?.agentSince = nil
        shellLaunch?.notStarted = why
        onLaunchFailure?(self)
        Self.launchLog.notice("launch didn't start: \(why.rawValue, privacy: .public)")
    }

    private func endShellLaunch(_ outcome: String?) {
        guard let launch = shellLaunch else { return }
        try? FileManager.default.removeItem(at: launch.commandBegan)
        shellLaunch = nil
        if let outcome { Self.launchLog.notice("\(outcome, privacy: .public)") }
    }
}
