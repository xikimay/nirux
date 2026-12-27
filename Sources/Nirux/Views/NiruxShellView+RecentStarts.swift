import AppKit

// MARK: - What others just started (RecentStarts)

extension NiruxShellView {
    /// `answer` for a start_task of `caller`'s agent: what others just
    /// started follows it, unless the call failed.
    func withRecentStarts(for caller: WorkspaceState, agentUUID: String, _ answer: @escaping LeadAnswer) -> LeadAnswer {
        { [weak self] text, isError in
            let note = isError ? nil : self?.recentStarts(besides: caller, agentUUID: agentUUID)
            answer([text, note].compactMap { $0 }.joined(separator: "\n"), isError)
        }
    }

    func recentStarts(besides caller: WorkspaceState, agentUUID: String) -> String? {
        guard let space = profiles.first(where: { $0.id == caller.profileID }) else { return nil }
        let parentTitles = listedParentTitles(in: space.id)
        let others = workspaceStore.visibleWorkspaceIndices(in: space.id).map { workspaces[$0] }.compactMap { task -> RecentStarts.Other? in
            guard let start = task.taskStart, task !== caller, !task.isLead, !task.isInactive, !task.isClosing else { return nil }
            // As list_tasks: a Lead's terminals are one Lead, a task's agents each have their own sub-tasks.
            if let asker = start.askedBy, asker.workspaceID == caller.id, caller.isLead || asker.agentUUID == agentUUID { return nil }
            return RecentStarts.Other(
                place: taskListPlace(task, in: space, parentTitle: parentTitles[task.id]), goal: Self.leadContextText(task.purpose),
                starter: starter(of: task, start, besides: caller), startedAt: start.at
            )
        }
        let hasLead = !caller.isLead && leadWorkspace(inSpace: space.id) != nil
        return RecentStarts.note(others, now: Date().timeIntervalSince1970, listener: hasLead ? "the user or the Lead" : "the user")
    }

    private func starter(of task: WorkspaceState, _ start: TaskStart, besides caller: WorkspaceState) -> String {
        guard let askedBy = start.askedBy else { return task.startedByAgent ? "another agent" : "the user" }
        guard let asker = workspaces.first(where: { $0.id == askedBy.workspaceID && !$0.isClosing }) else { return "another agent" }
        if asker === caller { return "another agent of this task" }
        if asker.isLead { return asker.profileID == task.profileID ? "the Lead" : "another space's Lead" }
        return "the agent of “\(MissionPromptText.quoted(asker.title))”"
    }
}
