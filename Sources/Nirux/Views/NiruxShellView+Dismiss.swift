import Foundation

// MARK: - Dismiss: what a row says needs the user, put aside unanswered

extension NiruxShellView {
    /// Dismiss on a card or in a row's menu. The user dealt with the row:
    /// it leaves the catch-up card, and the turn end its workspace kept for
    /// a user away is seen.
    func dismiss(_ dismissal: SidebarDismissal) {
        defer { updateSidebar() }
        guard let workspace = putAside(dismissal), let index = workspaces.firstIndex(where: { $0 === workspace }) else { return }
        noteCatchUpTaskAnswered(workspaceIndex: index)
        if workspace.notification == .finished { workspace.notification = nil }
    }

    /// The workspace that said it; nil when it no longer did, or it couldn't be saved.
    private func putAside(_ dismissal: SidebarDismissal) -> WorkspaceState? {
        switch dismissal {
        case let .turnQuestion(columnID, askedAt):
            guard let place = liveColumn(where: { $0.id == columnID }), place.column.pty?.dismissAgentQuestion(askedAt: askedAt) == true
            else { return nil }
            return place.workspace
        case .missionQuestion(let id):
            return putAsideMissionQuestion(id)
        case .restingQuestion(let columnID):
            guard let place = liveColumn(where: { $0.id == columnID }), place.column.dismissRestingQuestion() else { return nil }
            saveState()
            return place.workspace
        case let .followUpStop(workspaceID, words):
            guard let workspace = workspaces.first(where: { $0.id == workspaceID }), followUpRow(of: workspace) == .stopped(words),
                  let pullRequest = workspace.prInfo else { return nil }
            let now = sideEffects.wallNow().timeIntervalSince1970
            prFollowUpCenter.updateEntry(pullRequest.url, space: workspace.profileID, now: now, open: openPullRequests) { $0.stop?.seenAt = now }
            putOutAlert(in: workspace)
            return workspace
        case .leadOptions(let workspaceID):
            guard let lead = workspaces.first(where: { $0.id == workspaceID }),
                  let agent = lead.leadTerminal?.pty?.foregroundProcess(snapshot: ProcessSnapshot())?.instance else { return nil }
            lead.dismissedLeadOptions = (agent, currentLeadOptions(in: lead))
            return lead
        }
    }

    private func putAsideMissionQuestion(_ id: String) -> WorkspaceState? {
        if let workspace = workspaces.first(where: { squadQuestion(in: $0)?.question.questionID == id }) {
            workspace.squad?.dismissWait()
            saveState()
            return workspace
        }
        let store = MissionStore.shared
        guard store.dismissQuestion(id) else {
            if store.isWaiting(onQuestion: id) { showToast("Couldn’t save it. Try again.", tone: .error) }
            return nil
        }
        return store.missions.first { $0.events.contains { $0.id == id } }.flatMap { mission in
            workspaces.first { $0.id == mission.childWorkspaceID }
        }
    }

    /// An archived task asks nothing: what it asked the user is put aside,
    /// or its row would stay listed, amber, in the folded Archived list; and
    /// the turn end kept for a user away is seen, as when one is dismissed
    /// from its row.
    func dismissQuestions(in workspace: WorkspaceState) {
        var asked = workspace.columns.filter { $0.pty?.dismissAgentQuestion() == true }.count
        // One put aside may uncover the next.
        while let question = questionHandedToUser(in: workspace), putAsideMissionQuestion(question) != nil { asked += 1 }
        if asked > 0, workspace.notification == .finished { workspace.notification = nil }
    }

    private func questionHandedToUser(in workspace: WorkspaceState) -> String? {
        if let question = squadQuestion(in: workspace)?.question, question.handOff != nil { return question.questionID }
        return MissionStore.shared.missions.lazy.filter { $0.childWorkspaceID == workspace.id }.flatMap(\.waitingQuestions).first {
            $0.dismissedAt == nil && ($0.handedToUserBecause != nil || self.missionQuestionsHandedToUser[$0.id] != nil)
        }?.id
    }
}
