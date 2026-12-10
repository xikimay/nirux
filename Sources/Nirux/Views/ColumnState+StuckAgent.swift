import AppKit

// MARK: - Agent that died mid-turn

extension ColumnState {
    func survivingForegroundAgent(in snapshot: ProcessSnapshot) -> CodingAgent? {
        guard let lastForegroundAgent, snapshot.contains(lastForegroundAgent.instance) else { return nil }
        return lastForegroundAgent.interactiveAgent
    }

    /// Follow the agent in the foreground, to tell its exit from a suspend
    /// (Ctrl-Z keeps the process alive). Runs on every status refresh,
    /// before the status tick: the machine must still know whether a turn
    /// was in flight.
    func trackForegroundAgent(_ foregroundProcess: ForegroundProcess?, snapshot: ProcessSnapshot, now: TimeInterval) {
        guard let pty else { return }
        if let foregroundProcess, foregroundProcess.agent != nil {
            if pty.agentMidTurnExit != nil { pty.clearAgentMidTurnExit() }
            lastForegroundAgent = foregroundProcess
            lastForegroundAgentSeenAt = now
            return
        }
        // An empty snapshot can't tell; a process still listed is suspended:
        // keep watching it.
        guard let process = lastForegroundAgent, !snapshot.isEmpty, !snapshot.contains(process.instance) else { return }
        lastForegroundAgent = nil
        // A headless run has no conversation to come back to.
        guard let agent = process.interactiveAgent else { return }
        pty.noteAgentExited(AgentMidTurnExit(
            agent: agent,
            exitedAt: now,
            lastSeenAt: lastForegroundAgentSeenAt,
            sessionID: agent == .claude ? lastConfirmedClaudeSessionID(of: process.instance) : nil,
            arguments: process.arguments,
            firedHooks: claudeHooksFired(by: process.instance)
        ))
    }

    /// Show an agent's mid-turn exit over the terminal, or take the notice
    /// down (nil) once it no longer applies.
    func showAgentExit(_ exit: AgentMidTurnExit?) {
        guard let exit, pty?.hasExited == false, view.window != nil, let terminal = terminalView else {
            agentExitOverlay?.isHidden = true
            return
        }
        let content = ShellExitedOverlay.Content.agentExited(processName: exit.agent.rawValue)
        let wasShowing = isShowingAgentExit
        if let overlay = agentExitOverlay {
            guard !wasShowing || overlay.content != content else { return }
            overlay.configure(content)
        } else {
            let overlay = ShellExitedOverlay(content: content)
            overlay.onRestart = { [weak self] in self?.onResumeExitedAgent?() }
            overlay.onDismiss = { [weak self] in self?.dismissAgentExit() }
            view.addSubview(overlay)
            agentExitOverlay = overlay
        }
        // Like the shell's overlay: the find bar would sit under it.
        if !wasShowing { closeFindBar() }
        agentExitOverlay?.frame = terminal.frame
        agentExitOverlay?.isHidden = false
    }

    /// The user dealt with the exit (Dismiss, or typing at the shell).
    func dismissAgentExit() {
        pty?.clearAgentMidTurnExit()
        agentExitOverlay?.isHidden = true
    }

    var isShowingAgentExit: Bool { agentExitOverlay?.isHidden == false }

    /// A keystroke for the terminal while the notice shows.
    func dismissAgentExitOnTyping() {
        if isShowingAgentExit { dismissAgentExit() }
    }
}
