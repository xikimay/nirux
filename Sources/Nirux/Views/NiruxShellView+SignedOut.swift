import AppKit

/// What the user heard of a sign-out.
struct SignedOutAlert {
    var isRaised = false
    var isPosted = false
}

// MARK: - Claude signed out: one alert for all its agents

extension NiruxShellView {
    static func signedOutTitle(tasks: Int) -> String {
        "Claude is signed out: \(tasks) \(tasks == 1 ? "task" : "tasks") stopped"
    }

    /// `column`'s turn failed because Claude is signed out, away from the
    /// user's eyes. One login serves every agent: the first task raises the
    /// alert, the next ones only change its count.
    func agentSignedOut(in task: WorkspaceState, column: ColumnState) {
        let tasks = signedOutTasks(snapshot: readsProcesses())
        if tasks.count <= 1 { signedOutAlert = SignedOutAlert() }
        if !signedOutAlert.isRaised {
            signedOutAlert.isRaised = true
            task.raiseNotification(.finished)
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        task.onMetadataChanged?()
        let goesOn = tasks.allSatisfy { SpaceDefaultsStore.defaults(forSpace: $0.profileID).resumesWorkOnRelaunch }
        if NiruxNotifier.shared.postSignedOut(
            workspaceID: task.id, columnIndex: task.columns.firstIndex { $0 === column }, title: Self.signedOutTitle(tasks: max(1, tasks.count)),
            body: goesOn ? "Sign in with /login in one of them: they all go on." : "Sign in with /login in one of them.",
            isUpdate: signedOutAlert.isPosted
        ) { signedOutAlert.isPosted = true }
    }

    /// Claude was signed in at `time`: a running `claude` takes the new login
    /// at its next request.
    func claudeSignedIn(at time: TimeInterval) {
        let snapshot = readsProcesses()
        for column in signedOutTasks(snapshot: snapshot).flatMap(\.columns) where column.isSignedOut(snapshot: snapshot) {
            column.pty?.noteSignedIn(at: time)
        }
        if signedOutTasks(snapshot: snapshot).isEmpty { NiruxNotifier.shared.withdrawSignedOut() }
    }

    private func signedOutTasks(snapshot: ProcessSnapshot) -> [WorkspaceState] {
        workspaces.filter { task in !task.isInactive && task.columns.contains { $0.isSignedOut(snapshot: snapshot) } }
    }
}
