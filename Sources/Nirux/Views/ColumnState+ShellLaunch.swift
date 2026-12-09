import AppKit
import os

/// An agent's launch line typed into a column's shell, followed until the
/// shell runs it.
struct ShellLaunch {
    /// What the shell was at when the line went in at its prompt.
    struct Typed {
        /// `PtySession.lastInputAt`: a key after it is the user's.
        let inputAt: TimeInterval
        /// The user typed before the line, their keys ahead of it.
        let afterUserKeys: Bool
        /// `PtySession.shellTimes.children`: a program the shell ran since adds
        /// to it, the line's or its prompt's own worker.
        let childrenTime: UInt64
        /// `PtySession.shellTimes.own`, read once a second: grown, the shell still works on the line.
        var shellTime: UInt64
        var shellTimeAt: TimeInterval
    }

    let id = UUID()
    let command: String
    let shellGeneration: Int
    let patience: TimeInterval
    var deadline: TimeInterval
    /// With no prompt by then, the launch runs as the command of a new shell;
    /// typed, a shell still at work on it has until then.
    var lastChance: TimeInterval
    /// `PtySession.lastInputAt` when asked: a key after it is the user's.
    let inputAt: TimeInterval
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
    /// that never went in, or that the shell doesn't run within `patience`, is
    /// run as the command of a new shell, as Resume with… does. Keys the user
    /// types first leave it to them, but for a prompt it still finds; a shell
    /// with a program running in it counts as having run the line. Patience
    /// counts from the shell's start, the last chance from the call, then from
    /// the typing; `now` is `ProcessInfo.systemUptime`.
    func launchInShell(_ command: String, patience: TimeInterval = shellLaunchPatience, now: TimeInterval) {
        if shellLaunch != nil { Self.launchLog.notice("launch replaced before it ran") }
        let launch = ShellLaunch(
            command: command, shellGeneration: shellGeneration, patience: patience, deadline: now + patience,
            lastChance: now + 12 * patience, inputAt: pty?.lastInputAt ?? 0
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
        guard launch.shellGeneration == shellGeneration, !isClosing, !isRestartingShell, let pty, !pty.hasExited else {
            return Self.launchLog.notice("launch dropped: its terminal ended or restarted")
        }
        let times = pty.shellTimes
        if pty.shellPID == nil {
            guard now < launch.lastChance else { return Self.launchLog.notice("launch dropped: its shell never started") }
            launch.deadline = now + launch.patience
        } else if var typed = launch.typed {
            if !pty.shellIsInFront || (times.map { $0.children != typed.childrenTime } ?? false) {
                return Self.launchLog.notice("launch ran")
            }
            if pty.lastInputAt > typed.inputAt { return Self.launchLog.notice("launch left to the user's keys") }
            let works = times.map { $0.own != typed.shellTime } ?? false
            if now - typed.shellTimeAt >= 1, let times {
                typed.shellTime = times.own
                typed.shellTimeAt = now
            }
            launch.typed = typed
            guard now < launch.deadline || (works && now < launch.lastChance) else {
                if typed.afterUserKeys { return Self.launchLog.notice("launch left to the user's keys") }
                // With job control off, what the line started shares the shell's group.
                if let pid = pty.shellPID, ProcessSnapshot().tree(of: pid).contains(where: { $0.process.pid != pid && getpgid($0.process.pid) == pid }) {
                    return Self.launchLog.notice("launch ran: a program runs in its shell")
                }
                Self.launchLog.notice("launch didn't run: starting it as the shell's command")
                return runInNewShell(launch.command)
            }
        } else if pty.shellReadsLine, let times {
            type(&launch, into: pty, times: times, now: now)
        } else if now >= launch.deadline, pty.lastInputAt > launch.inputAt {
            return Self.launchLog.notice("launch left to the user's keys")
        } else if now >= launch.lastChance {
            Self.launchLog.notice("launch found no prompt: starting it as the shell's command")
            return runInNewShell(launch.command)
        } else if now >= launch.deadline, let times {
            let multiplexer = pty.readsKeysAsTyped && pty.frontProgram.map(Self.multiplexers.contains) == true
            if multiplexer || (pty.shellIsInFront && launch.command.utf8.count < PtySession.inputQueueBytes - 64) {
                Self.launchLog.notice("launch typed with no prompt after \(launch.patience, privacy: .public) s")
                type(&launch, into: pty, times: times, now: now)
            } else if !launch.toldLate {
                Self.launchLog.notice("launch waits: no prompt after \(launch.patience, privacy: .public) s")
                launch.toldLate = true
            }
        }
        shellLaunch = launch
        followShellLaunch(launch)
    }

    private func type(_ launch: inout ShellLaunch, into pty: PtySession, times: (own: UInt64, children: UInt64), now: TimeInterval) {
        let afterUserKeys = pty.lastInputAt > launch.inputAt
        pty.sendShellLaunchCommand(launch.command)
        launch.typed = ShellLaunch.Typed(
            inputAt: pty.lastInputAt, afterUserKeys: afterUserKeys, childrenTime: times.children, shellTime: times.own, shellTimeAt: now
        )
        launch.deadline = now + launch.patience
        launch.lastChance = now + 12 * launch.patience
    }

    /// A job that outlives the hang-up leaves the terminal ended, its overlay saying so.
    private func runInNewShell(_ command: String) {
        restartTerminal(running: command) { remaining in
            if !remaining.isEmpty { Self.launchLog.notice("launch not started: \(remaining, privacy: .public) outlived the shell") }
            return true
        }
    }
}
