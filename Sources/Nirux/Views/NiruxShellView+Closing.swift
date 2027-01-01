import AppKit

// MARK: - Closing Columns & Workspaces

/// Every path that closes a column or a workspace — ⌘W and the sidebar's
/// Close Column / Close Workspace — goes through `WorkspaceClosePolicy`,
/// so a live agent is never killed without confirmation. A space's Lead
/// and its Claude column close only when the Lead is turned off
/// (`stopLead`).
extension NiruxShellView {
    /// A column that was closing stays after all (its sibling went first):
    /// it isn't left invisible, nor without its light.
    private func abortColumnClose(_ column: ColumnState, in workspace: WorkspaceState) {
        column.isClosing = false
        column.view.alphaValue = 1
        column.view.layer?.removeAnimation(forKey: ColumnState.passKey)
        workspace.showShadows()
        applyAgentLights()
    }

    func closeActiveColumn() {
        // A squad's thread stays: ⌘W there closes no agent.
        guard let workspace = activeWorkspace, !workspace.isThreadFocused,
              let closingColumn = workspace.columns[safe: workspace.focusedIndex],
              !closingColumn.isClosing // repeat ⌘W during its exit animation
        else { return }
        guard closingColumn !== workspace.leadTerminal else { return refuseClosingLead(workspace) }
        // Last column closes the workspace — same confirmation as the sidebar.
        guard closingColumn.isFront || workspace.openRowColumns.count > 1 else { return requestCloseWorkspace(at: activeWSIndex) }
        // Up without the focus, the front column goes back first.
        if workspace.isFrontShown, !closingColumn.isFront { return hideFront(in: workspace) }
        guard let unsent = confirmCloseColumn(closingColumn, in: workspace) else { return }
        afterUnsavedEdits(in: [closingColumn]) { [weak self] in
            guard let self, self.canStillClose(closingColumn, in: workspace) else { return }
            self.animateColumnClose(closingColumn, in: workspace)
            self.offerToCopy(unsent)
        }
    }

    private func animateColumnClose(_ closingColumn: ColumnState, in workspace: WorkspaceState) {
        closingColumn.isClosing = true
        // It takes a card still arriving: behind its neighbours again.
        closingColumn.isArriving = false
        closingColumn.updateDepth()
        // Its light leaves with it.
        applyAgentLights()
        workspace.showShadows()

        // It recedes and fades from where it shows, then goes; with Reduce
        // motion it only fades.
        closingColumn.pass(
            to: agentLightsMayMove ? Self.closeScale : 1, alpha: 0, duration: Self.closeDuration,
            curve: CAMediaTimingFunction(controlPoints: 0.4, 0, 0.6, 1)
        ) { [weak self] in
            self?.finishColumnClose(closingColumn, in: workspace)
        }
    }

    /// The exit animation of `closingColumn` is over: it goes, unless
    /// nothing is left to remove after all.
    func finishColumnClose(_ closingColumn: ColumnState, in workspace: WorkspaceState) {
        closingColumn.view.layer?.removeAnimation(forKey: ColumnState.passKey)
        // By identity: the index can shift during the animation.
        guard closingColumn.isFront || workspace.columns.filter({ !$0.isFront }).count > 1,
              let closingIndex = workspace.columns.firstIndex(where: { $0 === closingColumn })
        else {
            abortColumnClose(closingColumn, in: workspace)
            return
        }
        // Still focused: the user lands on its neighbour. An agent's open
        // during the animation focused its editor without the keyboard
        // instead.
        let landsOnNeighbour = workspace.columns[safe: workspace.focusedIndex] === closingColumn
        workspace.closeColumn(at: closingIndex)
        // The others glide into place, a lone one back to the middle.
        relayout(animated: true)
        updateSidebar()
        focusActiveTerminal(in: window, editorTakesKeyboard: landsOnNeighbour && activeWorkspace === workspace)
    }

    /// Close-workspace entry point for the sidebar menu and for ⌘W on a
    /// workspace's last column: confirm before killing live agent sessions
    /// or multi-column workspaces. `turningLeadOff` (Space Settings › Lead)
    /// is the one way a Lead closes. `closed`: once it closes, by this
    /// request or another; never when the user cancels.
    func requestCloseWorkspace(at index: Int, turningLeadOff: Bool = false, then closed: @escaping @MainActor () -> Void = {}) {
        guard let workspace = workspaces[safe: index] else { return }
        guard !workspace.isClosing else { return closed() }
        guard !workspace.isLead || turningLeadOff else { return refuseClosingLead(workspace) }
        guard !cloudHolds(workspace) else { return refuseClosingOnlineTask(workspace) }
        let columns = workspace.openColumns
        let snapshot = ProcessSnapshot()
        let agents = columns.compactMap { $0.liveAgent(snapshot: snapshot) }
        let context = WorkspaceClosePolicy.Context(
            isLast: workspaceStore.remainingWorkspaceCount <= 1,
            isStarting: workspace.isStarting,
            columnCount: columns.count,
            liveAgents: agents,
            isWorktreeBacked: GitWorktree.isLinkedWorktree(at: workspace.cwd)
        )
        switch (WorkspaceClosePolicy.decision(for: context), workspace.isResident) {
        case (.close, false):
            break
        case (.confirm(let details), false):
            guard confirmDestructiveClose(
                message: "Close workspace “\(workspace.title)”?",
                details: details,
                confirmTitle: "Close Workspace"
            ) else { return }
        // A kept agent is never archived: closed, it is gone.
        case (let decision, true):
            var details: [String] = if case .confirm(let details) = decision { details }
                else { context.isWorktreeBacked ? [WorkspaceClosePolicy.worktreeStays] : [] }
            details += Self.closedAgentDetails(wake: workspace.wake, watch: workspace.watch, asking: workspace.asking.map(answererName))
            guard confirmDestructiveClose(
                message: "Close agent “\(workspace.title)”?", details: details, confirmTitle: Self.closeAgentConfirmTitle
            ) else { return }
        }
        afterUnsavedEdits(in: workspace.openColumns) { [weak self] in
            // Main-queue work can mutate `workspaces` while a modal runs or
            // a save lands (worktree creation finishing, a prior close's
            // deferred removal) — re-resolve the index by identity before
            // closing.
            guard let self else { return }
            guard self.workspaces.contains(where: { $0 === workspace }), !workspace.isClosing else { return closed() }
            self.keepOneOpen(besides: workspace)
            guard let index = self.workspaces.firstIndex(where: { $0 === workspace }) else { return }
            self.closeWorkspace(at: index, turningLeadOff: turningLeadOff)
            guard workspace.isClosing else { return }
            if workspace.mustVerifyMissionFolder { self.showToast(WorkspaceState.legacyMissionCloseNotice) }
            self.offerToCopy(agents.compactMap(\.unsent))
            closed()
        }
    }

    /// Nirux keeps one workspace open: closing the last one, a plain one
    /// opens in its space first.
    func keepOneOpen(besides workspace: WorkspaceState) {
        guard workspaceStore.remainingWorkspaceCount <= 1 else { return }
        addWorkspace(profileID: workspace.profileID)
        saveState()
    }

    static let copyUnsentTitle = "Copy Text"

    /// Text a closed session's prompt held, while the banner shows.
    func offerToCopy(_ unsent: [UnsentText]) {
        guard let action = copyAction(unsent) else { return }
        presentBanner("Closed with text not sent at its prompt.", actions: [action])
    }

    /// The same for the Lead's closes, which the user may not see: once they
    /// are in Nirux and no other banner shows, until they put it away.
    func presentLeftText() {
        guard !leftTexts.isEmpty, banner == nil || leftTextGeneration == bannerGeneration, sideEffects.appIsActive() else { return }
        let copy = copyAction(leftTexts.flatMap(\.unsent))
        let text = copy == nil ? "any text" : "text"
        presentBanner(
            leftTexts.count == 1 ? "“\(leftTexts[0].task)” was closed with \(text) not sent at its prompt."
                : "\(leftTexts.count) tasks were closed with \(text) not sent at their prompts.",
            actions: [copy].compactMap(\.self)
        )
        leftTextGeneration = bannerGeneration
    }

    /// Nil when Nirux read none of it.
    func copyAction(_ unsent: [UnsentText]) -> ActionBanner.Action? {
        let texts = unsent.compactMap { if case .read(let text) = $0 { text } else { nil } }
        guard !texts.isEmpty else { return nil }
        return ActionBanner.Action(title: Self.copyUnsentTitle) { [weak self] _ in
            self?.sideEffects.copyText(texts.joined(separator: "\n\n"))
            self?.showToast("Copied")
        }
    }

    /// Confirmation gate for closing one column of a multi-column workspace
    /// (⌘W, sidebar Close Column). The unsent text that goes with it, or none,
    /// when the column runs no live agent, or the user confirmed and the
    /// column is still there to close — main-queue work keeps running under
    /// the modal alert. Nil: it stays.
    func confirmCloseColumn(_ column: ColumnState, in workspace: WorkspaceState) -> [UnsentText]? {
        if protectsCloudWorker(column, in: workspace) {
            refuseClosingOnlineTask(workspace)
            return nil
        }
        let agent = column.pty == nil ? nil : column.liveAgent(snapshot: ProcessSnapshot())
        guard let details = WorkspaceClosePolicy.columnConfirmation(for: agent), let agent else { return [] }
        guard confirmDestructiveClose(
            message: agent.isPaused ? "Close paused \(agent.agent.name) column?" : "Close column running \(agent.agent.name)?",
            details: details,
            confirmTitle: "Close Column"
        ), canStillClose(column, in: workspace) else { return nil }
        return agent.unsent.map { [$0] } ?? []
    }

    /// The column is still there to close after a question, which main-queue
    /// work kept running under, or a save.
    private func canStillClose(_ column: ColumnState, in workspace: WorkspaceState) -> Bool {
        !protectsCloudWorker(column, in: workspace) && workspaces.contains { $0 === workspace } && !workspace.isClosing
            && (column.isFront || workspace.openRowColumns.count > 1) && workspace.openColumns.contains { $0 === column }
    }

    /// Close a specific column of a specific workspace (sidebar context
    /// menu). The ⌘W path only reaches the focused column of the active
    /// workspace; this mirrors its non-animated bookkeeping.
    func closeColumn(workspaceIndex: Int, columnIndex: Int) {
        guard let workspace = workspaces[safe: workspaceIndex], !workspace.isClosing,
              let column = workspace.columns[safe: columnIndex], !column.isClosing,
              column.isFront || workspace.openRowColumns.count > 1
        else { return }
        guard column !== workspace.leadTerminal else { return refuseClosingLead(workspace) }
        guard let unsent = confirmCloseColumn(column, in: workspace) else { return }
        afterUnsavedEdits(in: [column]) { [weak self] in
            guard let self, self.canStillClose(column, in: workspace),
                  let currentIndex = workspace.columns.firstIndex(where: { $0 === column })
            else { return }
            workspace.closeColumn(at: currentIndex)
            // The others glide into place, a lone one back to the middle.
            self.relayout(animated: true)
            self.updateSidebar()
            self.focusActiveTerminal(in: self.window)
            self.saveState()
            self.offerToCopy(unsent)
        }
    }

    func closeWorkspace(at index: Int, refocusing: Bool = true, turningLeadOff: Bool = false) {
        guard workspaceStore.remainingWorkspaceCount > 1,
              let wsToRemove = workspaces[safe: index], !wsToRemove.isClosing,
              !wsToRemove.isLead || turningLeadOff
        else { return }
        // Its work would never come back from the server, its branch never go.
        guard !cloudHolds(wsToRemove) else { return refuseClosingOnlineTask(wsToRemove) }
        // The store keeps it until the exit animation ends — flag it so a
        // quick second ⌘W neither counts nor selects it meanwhile.
        wsToRemove.isClosing = true
        reconcileSquads()
        // Its terminals' scheduled starts would outlive a hang-up.
        wsToRemove.columns.forEach { $0.pty?.markClosed() }
        freezeThread(of: wsToRemove)
        // A question it asked, or was asked, ends with it.
        if settleTalks(now: Date().timeIntervalSince1970) { checkAgentWakes() }
        // Before its wait goes: a waiting task that never started gives its planned session back.
        if wsToRemove.isWaitingTask { unlinkPlanLine(of: wsToRemove) }
        closeMergeWaits(of: wsToRemove, now: Date().timeIntervalSince1970)
        retireCloudJournal(of: wsToRemove)
        // Closing the Lead turns it off: Space Settings says so at once.
        if wsToRemove.isLead { refreshSpaceSettingsLead() }
        giveBackWords(of: wsToRemove)
        // Only move the selection when the *active* workspace is going away —
        // closing another workspace from its context menu must not steal focus.
        // Not refocusing: keys typed next reach no terminal, neither the
        // closing one nor the next.
        if !refocusing, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: wsToRemove.containerView) {
            window?.makeFirstResponder(nil)
        }
        if index == activeWSIndex,
           let target = workspaceStore.fallbackIndexAfterClosingWorkspace(at: index, drawn: drawnOrder) {
            let changesSpace = workspaces[target].profileID != activeProfileID
            workspaceStore.selectWorkspace(at: target)
            // As any switch: its badge, git context and headers. Another
            // space shows at once, as when picked in the sidebar: a slide
            // from this space's strip would mean nothing there.
            refreshAfterWorkspaceSelection(animated: !changesSpace, focusing: refocusing)
        } else {
            relayout(animated: true)
            updateSidebar()
            if refocusing { focusActiveTerminal(in: window) }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            guard let removed = self.workspaceStore.removeWorkspace(wsToRemove) else { return }

            removed.containerView.removeFromSuperview()
            self.relayout(animated: false)
            self.updateSidebar()
        }
    }

    static let closeAgentConfirmTitle = "Close Agent"

    /// What closing a kept agent drops, and what stays.
    /// `asking`: the agent its open question asks.
    static func closedAgentDetails(wake: AgentWake?, watch: AgentWake?, asking: String? = nil) -> [String] {
        let dropped = wake.map { "Its wake on \(AgentWake.stamp($0.at, timeZone: .current)) is dropped." }
        let stops = watch.map { "It stops keeping an eye on “\($0.reason)”." }
        let withdrawn = asking.map { "Its question to “\($0)” is dropped." }
        return [dropped, stops, withdrawn, "Its conversations stay in Session History."].compactMap(\.self)
    }

    /// Return and Escape cancel; closing takes a click or ⌘D. The ⌘W that
    /// opened the alert may be an accident mid-prompt, and the keys that
    /// come next — Return to send, ⌘⌫ to clear the line — must not confirm
    /// the kill. Plain ⌘D is unbound in Nirux, so no reflex reaches it.
    /// Also used for other destructive confirmations (Delete Space, worktree
    /// clean-up). Past a dozen lines (or as much text), the details scroll
    /// instead of growing the alert.
    func confirmDestructiveClose(message: String, details: [String], confirmTitle: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if details.count > Self.inlineAlertDetailLimit
            || details.reduce(0, { $0 + $1.count }) > Self.inlineAlertCharacterLimit {
            alert.accessoryView = Self.scrollingDetails(details)
        } else {
            alert.informativeText = details.joined(separator: "\n")
        }
        return confirmDestructiveClose(alert, confirmTitle: confirmTitle)
    }

    /// `prepare`: the confirm button, before the alert shows.
    func confirmDestructiveClose(_ alert: NSAlert, confirmTitle: String, prepare: (NSButton) -> Void = { _ in }) -> Bool {
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let confirm = alert.addButton(withTitle: confirmTitle)
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = "d"
        confirm.keyEquivalentModifierMask = .command
        prepare(confirm)
        // A button holds one key equivalent and Cancel's is Return — route
        // Escape to it while the alert is up.
        let alertWindow = alert.window
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 0x35, NSApp.modalWindow === alertWindow else { return event }
            cancel.performClick(nil)
            return nil
        }
        defer { escapeMonitor.map(NSEvent.removeMonitor) }
        return runModal(alert) == .alertSecondButtonReturn
    }

    private static let inlineAlertDetailLimit = 12
    private static let inlineAlertCharacterLimit = 1_200

    private static func scrollingDetails(_ lines: [String]) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 240))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        text.string = lines.joined(separator: "\n")
        text.textContainerInset = NSSize(width: 4, height: 4)
        text.autoresizingMask = [.width]
        scroll.documentView = text
        return scroll
    }
}

extension WorkspaceState {
    /// Columns not already on their way out.
    var openColumns: [ColumnState] { columns.filter { !$0.isClosing } }
}

extension ColumnState {
    /// The recognized agent closing this column would kill, with the
    /// status its machine last computed, or the restored one it holds
    /// until it resumes (nothing runs: idle).
    func liveAgent(snapshot: ProcessSnapshot) -> WorkspaceClosePolicy.LiveAgent? {
        if let deferredAgent {
            return WorkspaceClosePolicy.LiveAgent(agent: deferredAgent.launch.agent, status: .idle, isPaused: true)
        }
        guard let pty, let agent = pty.terminalAgent(snapshot: snapshot) else { return nil }
        var live = WorkspaceClosePolicy.LiveAgent(agent: agent, machineStatus: pty.cachedAgentState, hookAgent: pty.hookAgent)
        live.unsent = pty.unsentText(at: pty.foregroundProcess(snapshot: snapshot))
        return live
    }
}
