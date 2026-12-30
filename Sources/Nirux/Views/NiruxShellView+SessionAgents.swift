import AppKit

// MARK: - One of a session's agents, over its terminal

extension ColumnState {
    /// What takes the keyboard in a terminal column: its terminal, or what covers it.
    var keyboardView: NSView? { cloudOverlay ?? agentView?.text ?? terminalView }

    func show(_ view: SessionAgentView) {
        guard let terminal = terminalView else { return }
        closeFindBar()
        view.terminalTracking = agentView?.terminalTracking ?? terminal.trackingAreas
        terminal.trackingAreas.forEach(terminal.removeTrackingArea)
        agentView?.removeFromSuperview()
        view.frame = terminal.frame
        self.view.addSubview(view, positioned: .above, relativeTo: terminal)
        agentView = view
        terminalHeader?.centerView = view.title
    }

    func leaveAgent() {
        guard let view = agentView else { return }
        let hadKeyboard = view.hasKeyboard
        view.reading?.cancel()
        agentView = nil
        if let terminalView { view.terminalTracking.forEach(terminalView.addTrackingArea) }
        terminalHeader?.centerView = nil
        if hadKeyboard { view.window?.makeFirstResponder(keyboardView) }
        view.removeFromSuperview()
    }
}

extension ColumnHeaderView.Status {
    static func sessionAgent(_ state: SidebarAgent.State) -> Self {
        switch state {
        case .working: Self(state.rawValue, tone: .working, icon: StateIcon(.working))
        case .needsYou: Self(state.rawValue, tone: .waiting, icon: StateIcon(mark: .needsYou))
        case .atRest, .ended: Self(state.rawValue, tone: .neutral)
        }
    }
}

extension NiruxShellView {
    /// The column in front, unless an agent's view hides its terminal, or the squad's thread has the keyboard.
    var columnOnScreen: ColumnState? {
        activeWorkspace.flatMap { workspace in workspace.keyboardIndex.flatMap { workspace.columns[safe: $0] } }.flatMap { $0.agentView == nil ? $0 : nil }
    }

    /// The agents of a column's session, for its row. On the open row, a click brings up those Nirux can read.
    func sidebarAgents(
        of column: ColumnState, in workspace: WorkspaceState, foreground: ForegroundProcess?, main: PtySession.AgentActivity
    ) -> [SidebarAgent] {
        guard let pty = column.pty else { return [] }
        guard workspace === activeWorkspace else { return pty.sidebarAgents(foreground: foreground, main: main) }
        let shown = column.agentView?.agent
        var agents = pty.sidebarAgents(foreground: foreground, main: main, shown: shown)
        for index in agents.indices {
            guard let id = agents[index].id, id == shown?.id || transcript(of: id, in: column, foreground: foreground) != nil else { continue }
            agents[index].place = SidebarAgent.Place(columnID: column.id, agentID: id)
            agents[index].isShown = id == shown?.id
        }
        if agents.contains(where: { $0.place != nil }) {
            agents[0].place = SidebarAgent.Place(columnID: column.id, agentID: nil)
            agents[0].isShown = shown == nil
        }
        return agents
    }

    /// The file `foreground`'s CLI keeps of the agent `id`, when it can be read.
    private func transcript(of id: String, in column: ColumnState, foreground: ForegroundProcess?) -> String? {
        let path: String? = switch foreground?.agent {
        case .claude where !id.contains("/"): column.pty?.transcriptPath.map { "\($0.dropLast(".jsonl".count))/subagents/agent-\(id).jsonl" }
        case .codex: column.pty?.codexRollout(of: id)
        case .agy where UUID(uuidString: id) != nil: agyTranscript(of: id)
        default: nil
        }
        return path.flatMap { !column.unreadableAgents.contains(id) && SessionAgentReader.canRead($0) ? $0 : nil }
    }

    func show(_ place: SidebarAgent.Place) {
        guard let found = liveColumn(where: { $0.id == place.columnID }),
              let index = workspaces.firstIndex(where: { $0 === found.workspace }) else { return }
        let column = found.workspace.columns[found.columnIndex]
        if let id = place.agentID { open(id, in: column, of: found.workspace) } else { column.leaveAgent() }
        switchToWorkspace(index, column: found.columnIndex)
        focusActiveTerminal(in: window)
        updateSidebar()
    }

    private func open(_ id: String, in column: ColumnState, of workspace: WorkspaceState) {
        guard column.agentView?.agent.id != id, let foreground = column.pty?.foregroundProcess(snapshot: noteShown(ProcessSnapshot())),
              let cli = foreground.agent, let path = transcript(of: id, in: column, foreground: foreground),
              let agent = column.pty?.agentsAtWork(foreground: foreground).first(where: { $0.id == id }) else { return }
        let view = SessionAgentView(SidebarAgent(agent, state: .working))
        view.onBack = { [weak self, weak column] isEscape in
            guard let self, let column else { return }
            leaveAgent(of: column, holdingEscape: isEscape)
        }
        column.show(view)
        let parser = SessionAgentTranscript(agent: cli, id: id, cwd: workspace.cwd, home: sideEffects.homeDirectory())
        follow(SessionAgentReader(path: path, parser: parser), in: view, of: column)
    }

    private func leaveAgent(of column: ColumnState, holdingEscape: Bool) {
        if holdingEscape { agentLeftAt = ProcessInfo.processInfo.systemUptime }
        column.leaveAgent()
        updateSidebar()
    }

    /// Takes in what the transcript gains, while the user can see it.
    private func follow(_ reader: SessionAgentReader, in view: SessionAgentView, of column: ColumnState) {
        view.reading = Task { [weak self, weak view, weak column] in
            var reader = reader
            while let next = await Task.detached(priority: .userInitiated, operation: { [reader] in reader.reading() }).value {
                guard !Task.isCancelled else { return }
                reader = next
                view?.show(reader.entries)
                repeat {
                    try? await Task.sleep(for: Self.sessionAgentPace)
                    guard !Task.isCancelled else { return }
                } while self?.isOnScreen(column) == false
            }
            guard !Task.isCancelled, let self, let view, let column, column.agentView === view else { return }
            if let id = view.agent.id { column.unreadableAgents.insert(id) }
            // An Esc on its way was for the view.
            leaveAgent(of: column, holdingEscape: view.hasKeyboard)
        }
    }

    private static let sessionAgentPace = Duration.milliseconds(500)

    private func isOnScreen(_ column: ColumnState?) -> Bool {
        guard let column, let window, let activeWorkspace else { return false }
        return sideEffects.windowShows(window) && activeWorkspace.columns.contains { $0 === column }
    }

    /// Esc, held or pressed twice on an agent's view, doesn't go on to the CLI under it, where it would stop a turn.
    func dropsEscape(_ event: NSEvent) -> Bool {
        guard event.keyCode == 0x35, let left = agentLeftAt else { return false }
        if event.isARepeat || event.timestamp - left < NSEvent.doubleClickInterval { return true }
        agentLeftAt = nil
        return false
    }
}
