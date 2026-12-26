import AppKit

/// What the user heard of a sign-out.
struct SignedOutAlert {
    var isRaised = false
    var isPosted = false
    /// The last sign-in.
    var signedInAt: TimeInterval = 0
}

// MARK: - Claude signed out: one alert for all its agents

extension NiruxShellView {
    static func signedOutTitle(tasks: Int) -> String {
        "Claude is signed out: \(tasks) \(tasks == 1 ? "task" : "tasks") stopped"
    }

    /// `column`'s turn failed because Claude is signed out; `alerts`: away
    /// from the user's eyes. One login serves every agent: the first one
    /// raises the alert, the next ones only change its count.
    func agentSignedOut(in task: WorkspaceState, column: ColumnState, alerts: Bool) {
        // Its request went out on the login the user has replaced since.
        if let began = column.pty?.agentLastPromptAt, began < signedOutAlert.signedInAt {
            column.pty?.noteSignedIn(at: .infinity, heardAt: Date().timeIntervalSince1970)
            task.onMetadataChanged?()
            return
        }
        guard alerts else { return }
        let snapshot = readsProcesses()
        let stopped = workspaces.filter { !$0.isInactive }.map { task in (task, agents: task.columns.filter { $0.isSignedOut(snapshot: snapshot) }.count) }
            .filter { $0.agents > 0 }
        // Archived, or its `claude` gone already.
        guard !stopped.isEmpty, !task.isInactive else { return column.notifyAgentAttention(reason: column.pty?.agentTurnFailure?.reason) }
        // The others quit, or their tasks were closed: a new sign-out.
        if stopped.reduce(0, { $0 + $1.agents }) <= 1 { (signedOutAlert.isRaised, signedOutAlert.isPosted) = (false, false) }
        if !signedOutAlert.isRaised {
            signedOutAlert.isRaised = true
            task.raiseNotification(.finished)
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        task.onMetadataChanged?()
        let goOn = stopped.allSatisfy { SpaceDefaultsStore.defaults(forSpace: $0.0.profileID).resumesWorkOnRelaunch }
        if NiruxNotifier.shared.postSignedOut(
            workspaceID: task.id, columnIndex: task.columns.firstIndex { $0 === column }, title: Self.signedOutTitle(tasks: stopped.count),
            body: goOn ? "Sign in with /login in one of them: they all go on." : "Sign in with /login in one of them.",
            isUpdate: signedOutAlert.isPosted
        ) { signedOutAlert.isPosted = true }
    }

    /// Claude was signed in at `time`: a running `claude` takes the new login
    /// at its next request.
    func claudeSignedIn(at time: TimeInterval) {
        let heardAt = Date().timeIntervalSince1970
        for column in workspaces.flatMap(\.columns) where column.failedSignedOut { column.pty?.noteSignedIn(at: time, heardAt: heardAt) }
        // One that failed since `time` stays stopped, and its alert up.
        guard !workspaces.contains(where: { !$0.isInactive && $0.columns.contains(where: \.failedSignedOut) }) else {
            return signedOutAlert.signedInAt = time
        }
        signedOutAlert = SignedOutAlert(signedInAt: time)
        NiruxNotifier.shared.withdrawSignedOut()
    }
}
