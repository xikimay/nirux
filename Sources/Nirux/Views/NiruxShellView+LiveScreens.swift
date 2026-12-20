import AppKit
import NiruxCore

extension NiruxShellView {
    var liveScreenEnabled: Bool {
        liveScreens.setting == true && !liveScreens.suspended && liveScreens.sessionAvailable()
    }

    func setLiveScreenInstallation(_ installation: UUID?, for server: URL) {
        if installation == nil, liveScreens.installation?.server != server { return }
        guard installation == nil || Self.currentCloudServer() == server else { return }
        let next = installation.map { LiveScreenConsent(server: server, installation: $0) }
        guard next != liveScreens.installation else { return }
        liveScreens.installation = next
        liveScreenAvailabilityChanged()
    }

    func liveScreenAvailabilityChanged() {
        liveScreens.generation = UUID()
        NotificationCenter.default.post(name: .liveScreenAvailabilityDidChange, object: self)
    }

    func liveScreenText(
        in task: WorkspaceState, journal: CloudJournal, binding: CloudJournal.Conversation,
        turn: PtySession.TurnMark, reader: LiveScreenReader
    ) -> String? {
        func resolve() -> (PtySession, LiveScreenReader.Terminal)? {
            guard liveScreenEnabled, !task.isLead, task.leadAgentUUID == nil, journal.leadGeneration == nil,
                  let current = task.cloudJournal, current.leadGeneration == nil, current.retiredAt == nil,
                  current.server == journal.server, current.line.key == journal.line.key,
                  current.line.taskID != nil, current.line.taskID == journal.line.taskID,
                  current.agent == journal.agent, journal.conversation == binding, binding.process == turn.process,
                  let settings = Persistence.load()?.settings,
                  settings.showsAllSpacesInCloud || showsTasksInCloud(inSpace: task.profileID) == true,
                  directAllowed(task, journal: journal), cloudJournalCenter.stopServers.contains(journal.server),
                  hooksReadBeforeTyping() else { return nil }
            let process = turn.process
            let snapshot = readsProcesses()
            guard process.startedAt > 0, snapshot.hasExecuted(process.pid),
                  let (column, pty, front) = directAgent(task, binding: binding, process: process, snapshot: snapshot),
                  column.launchEnvironment?[LeadChannel.environmentKey] == "",
                  column.hasSurface, column.deferredAgent == nil, pty.isProcessInForegroundJob(process, snapshot: snapshot),
                  let shell = pty.shellPID, let device = snapshot.terminalDevice(of: shell),
                  snapshot.terminalDevice(of: process.pid) == device,
                  snapshot.isProcess(process, inForegroundProcessGroupOf: process.pid),
                  !sideEffects.sharesTerminalInput(snapshot, process),
                  !pty.hasPromptDraft, !pty.dialogWaitsForKeys, pty.agentVisibleDialog(foreground: front) == nil,
                  pty.saysItWorks(front), pty.stoppableTurn(of: front) == turn else { return nil }
            switch journal.agent {
            case .claude:
                guard pty.agentTurnEmitter == process, PtySession.sessionRecord(of: process).showsTurn(of: process) else { return nil }
            case .codex:
                let paths = Set(Self.rollouts(heldBy: process, in: snapshot))
                guard pty.codexStatus(of: process)?.state == .working, paths.count == 1,
                      paths.first?.hasSuffix("-\(binding.session).jsonl") == true else { return nil }
            case .agy:
                guard column.boundAgySessionID(of: process) == binding.session, !pty.agyDialogWaits(of: process) else { return nil }
            }
            guard let surface = TerminalScreenText.activeSurface(pty.terminalSession) else { return nil }
            return (pty, .init(generation: liveScreens.generation, surfaceGeneration: column.surfaceGeneration,
                               space: task.profileID, line: journal.line.key,
                               agent: journal.agent, turn: turn, binding: binding, input: pty.lastInputAt,
                               changes: pty.saidChanges, surface: surface))
        }
        guard let (pty, terminal) = resolve() else {
            reader.reset()
            return nil
        }
        return reader.read(pty, terminal: terminal) {
            guard let (same, proof) = resolve() else { return false }
            return same === pty && proof == terminal
        }
    }
}
