import AppKit

// MARK: - What others just started (RecentStarts)

extension NiruxShellView {
    /// `answer` for `caller`'s start_task: what others just started follows
    /// it, unless the call failed.
    func withRecentStarts(for caller: WorkspaceState, _ answer: @escaping LeadAnswer) -> LeadAnswer {
        { [weak self] text, isError in
            let note = isError ? nil : self?.recentStarts(besides: caller)
            answer([text, note].compactMap { $0 }.joined(separator: "\n"), isError)
        }
    }

    private func recentStarts(besides caller: WorkspaceState) -> String? {
        guard let space = profiles.first(where: { $0.id == caller.profileID }) else { return nil }
        let parentTitles = listedParentTitles(in: space.id)
        let others = workspaceStore.visibleWorkspaceIndices(in: space.id).map { workspaces[$0] }.compactMap { task -> RecentStarts.Other? in
            guard let start = task.taskStart, start.askedBy != caller.id, task !== caller,
                  !task.isLead, !task.isInactive, !task.isClosing else { return nil }
            return RecentStarts.Other(
                place: taskListPlace(task, in: space, parentTitle: parentTitles[task.id]), goal: Self.leadContextText(task.purpose),
                starter: starter(of: task, start), startedAt: start.at
            )
        }
        let hasLead = !caller.isLead && leadWorkspace(inSpace: space.id) != nil
        return RecentStarts.note(others, now: Date().timeIntervalSince1970, listener: hasLead ? "the user or the Lead" : "the user")
    }

    private func starter(of task: WorkspaceState, _ start: TaskStart) -> String {
        guard let askedBy = start.askedBy else { return task.startedByAgent ? "another agent" : "the user" }
        guard let asker = workspaces.first(where: { $0.id == askedBy && !$0.isClosing }) else { return "another agent" }
        return asker.isLead ? "the Lead" : "the agent of “\(MissionPromptText.quoted(asker.title))”"
    }
}
