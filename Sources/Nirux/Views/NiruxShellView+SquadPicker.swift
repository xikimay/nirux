import AppKit

struct SquadChoices {
    struct Unavailable: Equatable {
        let workspaceID: String
        let title: String
        let reason: String
        var columnID: UUID?
        var resumeAgy: String?
    }

    var available: [SquadCandidate] = []
    var unavailable: [Unavailable] = []

    @MainActor func seat(for task: WorkspaceState) -> SquadSeat {
        let choices = available.filter { $0.kept.workspaceID == task.id }
        return SquadSeat(name: AgentText.clean(task.title, maxLength: SquadTools.maxNameLength) ?? "", role: "",
                         keptID: choices.count == 1 ? choices[0].id : nil)
    }

    var listing: String {
        var lines = available.map { "\($0.label) · kept_id \($0.id)" }
        if lines.isEmpty { lines.append("No available kept agents. " + SquadTools.unavailable) }
        if !unavailable.isEmpty {
            lines.append("Unavailable (no kept_id):")
            lines += unavailable.map { "\($0.title) · \($0.reason)" }
        }
        if available.contains(where: { $0.agent == .agy }) { lines.append(SquadTools.agySetup) }
        return lines.joined(separator: "\n")
    }
}

extension NiruxShellView {
    func squadChoices(inSpace spaceID: String) -> SquadChoices {
        let ready = hooksReadBeforeTyping()
        let occupied = Set(workspaces.flatMap { $0.squad?.present.compactMap { $0.kept?.workspaceID } ?? [] })
        let snapshot = ProcessSnapshot()
        var choices = SquadChoices()
        for task in workspaces where task.profileID == spaceID && task.isResident && !task.isLead && !task.isClosing &&
            !task.isInactive && task.squad == nil && !task.startedOutsideNirux {
            func blocked(_ reason: String, column: ColumnState? = nil, resume: String? = nil) {
                var title = task.title
                if let column, task.columns.count > 1, let index = task.columns.firstIndex(where: { $0 === column }) {
                    title += " · Terminal \(index + 1)"
                }
                choices.unavailable.append(.init(workspaceID: task.id, title: title, reason: reason, columnID: column?.id, resumeAgy: resume))
            }
            if occupied.contains(task.id) { blocked("Already in a squad. Remove it there first."); continue }
            if cloudHolds(task) { blocked("On Nirux Cloud. Resume here first."); continue }
            if !ready { blocked("Reading agent hooks. Retry after they finish."); continue }
            let columns = task.columns.filter { !$0.isClosing && $0.agentUUID != nil && $0.pty != nil }
            if columns.isEmpty { blocked("No terminal. Reopen the original conversation here."); continue }
            for column in columns {
                guard let uuid = column.agentUUID else { continue }
                let front = column.pty?.foregroundProcess(snapshot: snapshot)
                let agent = column.deferredAgent?.launch.agent ?? front?.interactiveAgent
                guard let agent, agent.receivesMissionMessages else {
                    if let front, Shell.isShell(front.name), let id = column.lastAgyConversation, UUID(uuidString: id) != nil,
                       (column.pty?.agyTurn?.process).map(column.endedUnnamedTurn) != true,
                       lastCLI(of: column, in: task) == .agy, otherHolder(of: id, agent: .agy, outside: column, snapshot: snapshot) == nil {
                        blocked("Antigravity closed. Copy the resume command in New Squad and run it in this terminal.", column: column, resume: id)
                    } else {
                        blocked("No supported agent in front. Return to the original conversation here.", column: column)
                    }
                    continue
                }
                guard !column.runsUnprovableCodex(snapshot: snapshot), let conversation = squadConversation(of: column, foreground: front) else {
                    let why: String
                    switch agent {
                    case .agy: why = "Antigravity identity unknown. Reconnect nirux in /mcp. Resume the known ID with agy --no-server --conversation <id>."
                    case .codex: why = "Codex thread unknown. Use codex resume <thread-id>, or start with a prompt."
                    default: why = "Claude session unconfirmed. Resume the original session with hooks enabled."
                    }
                    blocked(why, column: column)
                    continue
                }
                if column.deferredAgent != nil, otherHolder(of: conversation.id, agent: agent, outside: column, snapshot: snapshot) != nil {
                    blocked("Conversation in use. Close the other session before resuming here.", column: column)
                    continue
                }
                choices.available.append(SquadCandidate(
                    kept: .init(spaceID: spaceID, workspaceID: task.id, conversation: conversation), agentUUID: uuid, title: task.title,
                    character: task.character ?? workspaceStore.drawnCharacter(of: task), agent: agent
                ))
            }
        }
        return choices
    }

    func proposeSquad(_ ids: [String]) {
        let space = activeProfileID
        let tasks = workspaces.filter { $0.profileID == space && ids.contains($0.id) && $0.isResident && !$0.isClosing && !$0.isInactive }
        guard !tasks.isEmpty, tasks.count == ids.count, tasks.count <= Squad.sizes.upperBound else { return showToast(Self.missingSquadAgent) }
        let choices = squadChoices(inSpace: space)
        var seats = tasks.map(choices.seat)
        if seats.count == 1 { seats.append(SquadSeat(name: "", role: "")) }
        showNewSquadSheet(seats: seats, spaceID: space, selection: choices)
    }

    func copySquadResume(_ entry: SquadChoices.Unavailable, inSpace space: String) {
        guard activeProfileID == space, let id = entry.resumeAgy,
              squadChoices(inSpace: space).unavailable.contains(entry) else { return showToast(Self.missingSquadAgent) }
        sideEffects.copyText("agy --no-server --conversation \(id)")
        showToast("Copied. Run at the shell in \(entry.title), then reopen the picker.")
    }
}
