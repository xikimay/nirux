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
        // Its request went out on the login the user has replaced since?
        column.pty?.noteSignedIn(at: signedOutAlert.signedInAt, heardAt: Date().timeIntervalSince1970)
        task.onMetadataChanged?()
        let snapshot = readsProcesses()
        // The others quit, or their tasks were closed: a new sign-out.
        if !workspaces.contains(where: { !$0.isInactive && $0.columns.contains { $0 !== column && $0.isSignedOut(snapshot: snapshot) } }) {
            (signedOutAlert.isRaised, signedOutAlert.isPosted) = (false, false)
        }
        let goesOn = !column.failedSignedOut && goesOnOnceSignedIn(column, in: task)
        guard alerts, !goesOn else { return }
        let stopped = workspaces.filter { !$0.isInactive && $0.columns.contains { $0.isSignedOut(snapshot: snapshot) } }
        // Signed in since, archived, or its `claude` gone already.
        guard column.failedSignedOut, !stopped.isEmpty, !task.isInactive else { return column.notifyAgentAttention(reason: column.pty?.agentTurnFailure?.reason) }
        if !signedOutAlert.isRaised {
            signedOutAlert.isRaised = true
            task.raiseNotification(.finished)
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        let goOn = stopped.allSatisfy { task in
            task.columns.allSatisfy { !$0.isSignedOut(snapshot: snapshot) || goesOnOnceSignedIn($0, in: task) }
        }
        if NiruxNotifier.shared.postSignedOut(
            workspaceID: task.id, columnIndex: task.columns.firstIndex { $0 === column }, title: Self.signedOutTitle(tasks: stopped.count),
            body: goOn ? "Sign in with /login in one of them: they all go on." : "Sign in with /login in one of them.",
            isUpdate: signedOutAlert.isPosted
        ) { signedOutAlert.isPosted = true }
    }

    /// A turn another agent's message started is left to the user.
    private func goesOnOnceSignedIn(_ column: ColumnState, in task: WorkspaceState) -> Bool {
        mayGoOnByItself(task) && column.pty?.agentTurnFailure?.leftToUser != true
            && column.agentUUID.map { isTalkTurn(of: task, agentUUID: $0) } != true
    }

    /// Claude was signed in at `time`: a running `claude` takes the new login
    /// at its next request.
    func claudeSignedIn(at time: TimeInterval) {
        let (snapshot, heardAt) = (readsProcesses(), Date().timeIntervalSince1970)
        // A turn's end may tell of an older one than was heard already.
        signedOutAlert.signedInAt = max(signedOutAlert.signedInAt, time)
        for column in workspaces.flatMap(\.columns) where column.failedSignedOut { column.pty?.noteSignedIn(at: time, heardAt: heardAt) }
        // One that failed since `time` stays stopped, and its alert up.
        guard !workspaces.contains(where: { !$0.isInactive && $0.columns.contains { $0.isSignedOut(snapshot: snapshot) } }) else { return }
        (signedOutAlert.isRaised, signedOutAlert.isPosted) = (false, false)
        NiruxNotifier.shared.withdrawSignedOut()
    }
}
