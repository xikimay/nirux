import AppKit

extension NiruxShellView {
    /// Resolve both identities even after a move, a relaunch or a terminal closing.
    func squadRecipient(_ member: Squad.Member, in owner: WorkspaceState) -> (workspace: WorkspaceState, column: ColumnState)? {
        guard !owner.isClosing, !owner.isInactive, !member.hasLeft else { return nil }
        let target: WorkspaceState
        if let kept = member.kept {
            guard kept.spaceID == owner.profileID,
                  let task = workspaces.first(where: { $0.id == kept.workspaceID }),
                  task.profileID == kept.spaceID, task.isResident, !task.isLead, !task.isInactive, !task.isClosing,
                  !task.startedOutsideNirux, task.squad == nil else { return nil }
            target = task
        } else {
            target = owner
        }
        guard let column = target.columns.first(where: { $0.agentUUID == member.agentUUID && !$0.isClosing }) else { return nil }
        return (target, column)
    }

    func squadOwner(of workspace: WorkspaceState, agentUUID: String) -> WorkspaceState? {
        guard !workspace.startedOutsideNirux else { return nil }
        return workspaces.first { owner in
            guard let member = owner.squad?.member(agentUUID) else { return false }
            return squadRecipient(member, in: owner)?.workspace === workspace
        }
    }

    /// Keep a departed member's lines, but never its mail or its place in another space.
    func reconcileSquads() {
        var occupied = Set<String>()
        for owner in workspaces {
            guard let squad = owner.squad else { continue }
            for member in squad.present {
                guard let kept = member.kept else { continue }
                if squadRecipient(member, in: owner) == nil || !occupied.insert(kept.workspaceID).inserted {
                    owner.squad?.leave(agentUUID: member.agentUUID)
                }
            }
        }
        let stale = pendingLeadNotices.filter { !isCurrentSquadMail($0) }
        guard !stale.isEmpty else { return }
        let places = MissionWaitHook.mailbox.places()
        for notice in stale { withdrawLetter(notice.waitID, at: places[notice.waitID]) }
        pendingLeadNotices.removeAll(where: stale.contains)
    }

    func isCurrentSquadMail(_ notice: LeadNotice) -> Bool {
        guard let id = notice.squadID else { return true }
        guard let owner = workspaces.first(where: { $0.id == id }),
              let member = owner.squad?.member(notice.agentUUID), member.mail?.id == notice.id else { return false }
        if owner.isInactive && member.kept == nil { return !owner.isClosing && owner.id == notice.workspaceID }
        return squadRecipient(member, in: owner)?.workspace.id == notice.workspaceID
    }

    func squadCandidates(inSpace spaceID: String) -> [SquadCandidate] {
        let occupied = Set(workspaces.flatMap { $0.squad?.present.compactMap { $0.kept?.workspaceID } ?? [] })
        let snapshot = ProcessSnapshot()
        return workspaces.flatMap { task -> [SquadCandidate] in
            guard task.profileID == spaceID, task.isResident, !task.isLead, !task.isClosing, !task.isInactive,
                  task.squad == nil, !task.startedOutsideNirux, !occupied.contains(task.id), !cloudHolds(task) else { return [] }
            return task.columns.compactMap { column in
                guard !column.isClosing, let uuid = column.agentUUID,
                      let agent = column.runningOrDeferredAgent(snapshot: snapshot) ?? column.startingAgent,
                      agent.receivesMissionMessages else { return nil }
                return SquadCandidate(
                    kept: .init(spaceID: spaceID, workspaceID: task.id), agentUUID: uuid, title: task.title,
                    character: task.character ?? workspaceStore.drawnCharacter(of: task), agent: agent
                )
            }
        }
    }

    func squadAgentList(inSpace spaceID: String) -> String {
        let agents = squadCandidates(inSpace: spaceID)
        guard !agents.isEmpty else { return "No available kept agents. Open their CLI, or resume their conversation first." }
        let lines = agents.map { "\($0.label) · kept_id \($0.id)" }.joined(separator: "\n")
        return lines + (agents.contains { $0.agent == .agy } ? SquadTools.agySetup : "")
    }

    static let missingSquadAgent = "A kept agent is no longer available. Choose an active agent in this space, once, in one squad only."

    /// Build the complete membership before opening anything or delivering a brief.
    func keptSquad(_ seats: [SquadSeat], shares: String, brief: String, inSpace spaceID: String) -> Squad? {
        guard SquadTools.problemWithKept(seats, brief: brief) == nil else { return nil }
        let available = squadCandidates(inSpace: spaceID)
        var squad = Squad(shares: shares, seats: [], sharedBrief: brief)
        for seat in seats {
            guard let candidate = available.first(where: { $0.id == seat.keptID }), candidate.join(&squad, as: seat) else { return nil }
        }
        return squad
    }

    func openKeptSquad(_ squad: Squad, inSpace spaceID: String, askedBy: NewTask.MissionParent?, activate: Bool) {
        let id = UUID().uuidString
        addWorkspace(
            title: squad.shares, profileID: spaceID, workspaceID: id, startedByAgent: !activate,
            taskStart: TaskStart(at: sideEffects.wallNow().timeIntervalSince1970, askedBy: askedBy),
            threadOnly: squad, activate: activate
        )
        if let owner = workspaces.first(where: { $0.id == id }) { carrySquadMail(in: owner) }
    }

    func addKeptAgent(_ seat: SquadSeat, in owner: WorkspaceState) -> Bool {
        guard !owner.isClosing, !owner.isInactive, workspaces.contains(where: { $0 === owner }),
              var squad = owner.squad, let candidate = squadCandidates(inSpace: owner.profileID).first(where: { $0.id == seat.keptID }),
              candidate.join(&squad, as: seat) else { return false }
        owner.squad = squad
        carrySquadMail(in: owner)
        return true
    }

    func removeKeptAgent(_ agentUUID: String, from owner: WorkspaceState) {
        guard owner.squad?.member(agentUUID)?.kept != nil else { return }
        owner.squad?.leave(agentUUID: agentUUID)
        saveState()
        updateSidebar()
    }
}

private extension SquadCandidate {
    func join(_ squad: inout Squad, as seat: SquadSeat) -> Bool {
        squad.join(kept, agentUUID: agentUUID, name: seat.name, role: seat.role, character: character)
    }
}
