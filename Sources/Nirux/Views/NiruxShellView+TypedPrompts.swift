import Foundation

// MARK: - Prompts Nirux types into an agent

extension NiruxShellView {
    /// The agents Nirux may type a prompt into: recognized, live agent
    /// processes only. Browser/editor columns, idle shells and exited
    /// terminals are never among them.
    func typedPromptTargets(
        in workspaces: [WorkspaceState]? = nil, snapshot: ProcessSnapshot = ProcessSnapshot()
    ) -> [TypedPromptTarget] {
        (workspaces ?? self.workspaces).flatMap { workspace in
            workspace.columns.enumerated().compactMap { columnIndex, column in
                makeTypedPromptTarget(
                    workspace: workspace,
                    column: column,
                    columnIndex: columnIndex,
                    snapshot: snapshot
                )
            }
        }
    }

    /// Types `prompt` into that agent and sends it (`typeMissionPrompt`) for
    /// the user's click (Address PR Feedback, Why Failed), unless it may be
    /// showing a dialog the text would answer; a toast tells one left unsent. Its turn end is then read: neither the
    /// prompt nor a verdict on its way alerts. Nirux's own messages wait
    /// instead (`PtySession.acceptsMissionMessage`).
    func sendTypedPrompt(agentUUID: String, prompt: String) -> TypedPromptResult {
        guard TypedPromptSanitizer.sanitize(prompt) != nil else { return .emptyPrompt }
        // A PermissionRequest may still wait out the hook queue's drain
        // debounce: apply it before deciding whether a dialog is open. One
        // a receiver is still writing may be.
        let read = AgentHookCenter.shared.drain()
        let snapshot = ProcessSnapshot()
        guard let place = liveColumn(where: { $0.agentUUID == agentUUID }),
              let session = makeTypedPromptTarget(
                  workspace: place.workspace, column: place.column, columnIndex: place.columnIndex, snapshot: snapshot
              ),
              let pty = place.column.pty, let front = pty.foregroundProcess(snapshot: snapshot)
        else { return .sessionUnavailable }
        if !read || session.pendingDialog != nil { return .blockedByDialog(session) }
        pty.notePromptFromClick()
        typeLine(prompt, into: pty, of: front, isMidTurn: session.status == .working, what: "your message", for: place.workspace.title)
        return .sent(session)
    }

    /// `typeMissionPrompt` for a line no agent sent, counted as the user's:
    /// a toast tells that `what` stayed unsent. `sent` runs at its Enter.
    func typeLine(
        _ text: String, into pty: PtySession, of front: ForegroundProcess, typedByNirux: Bool = false, isMidTurn: Bool = false,
        what: String, for title: String, sent: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        let title = MissionPromptText.quoted(title)
        typeMissionPrompt(text, into: pty, of: front, typedByNirux: typedByNirux, isMidTurn: isMidTurn) { [weak self] typed in
            if typed == .sent { sent() }
            if typed == .left, self?.isOpen(pty) == true {
                self?.showToast("None of \(what) reached “\(title)”: its agent left, or stopped reading.")
            }
            self?.reportUnsent(typed, what: what, for: title, telling: nil)
        } unanswered: { [weak self] in
            self?.reportUnanswered(what, by: title, telling: nil)
        }
    }

    private func makeTypedPromptTarget(
        workspace: WorkspaceState,
        column: ColumnState,
        columnIndex: Int,
        snapshot: ProcessSnapshot
    ) -> TypedPromptTarget? {
        guard let agentUUID = column.agentUUID,
              let pty = column.pty,
              pty.acceptsTypedPrompts(snapshot: snapshot)
        else { return nil }
        let activity = pty.taskActivity(foreground: pty.foregroundProcess(snapshot: snapshot), status: pty.cachedAgentState)
        return TypedPromptTarget(
            id: agentUUID,
            workspaceID: workspace.id,
            columnIndex: columnIndex,
            cwd: pty.childCwd ?? workspace.cwd,
            status: activity.status,
            pendingDialog: activity.codexChoice ?? pty.pendingAgentDialog?.reason
        )
    }
}
