import AppKit

extension NiruxShellView {
    func wireSquadNavigation() {
        sidebar.onOpenSquad = { [weak self] owner, member in self?.openSquadDestination(owner, member: member) }
        sidebar.onFoldSquad = { [weak self] id in
            guard let self, let owner = workspaces.first(where: { $0.id == id && !$0.isClosing && !$0.isInactive }),
                  owner.profileID == activeProfileID, owner.squad != nil else { return }
            owner.squadPosition.folded.toggle()
            updateSidebar()
            saveState()
        }
        sidebar.onFormSquad = { [weak self] ids in self?.proposeSquad(ids) }
        sidebar.onProposeMember = { [weak self] id, ownerID in
            guard let self, let owner = workspaces.first(where: { $0.id == ownerID && $0.profileID == self.activeProfileID }),
                  !owner.isInactive, !owner.isClosing else { return }
            showAddAgentSheet(in: owner, existing: true, selecting: id)
        }
    }

    func openSquadDestination(_ id: String, member: String? = nil) {
        guard let owner = workspaces.first(where: { $0.id == id && !$0.isClosing && !$0.isInactive }),
              let squad = owner.squad else { return }
        guard let member else {
            owner.isThreadFocused = true
            focusWorkspace(id: id)
            return
        }
        guard let seat = squad.member(member), let target = squadRecipient(seat, in: owner),
              let index = target.workspace.columns.firstIndex(where: { $0 === target.column }) else { return }
        if target.workspace !== activeWorkspace {
            focusWorkspace(id: target.workspace.id, column: index)
            guard target.workspace === activeWorkspace, target.workspace.isThreadFocused else { return }
        }
        target.column.leaveAgent()
        if target.workspace.keyboardIndex == index { focusActiveTerminal(in: window) }
        else { focusColumnByIndex(index) }
    }

    func announceSquad(_ workspace: WorkspaceState) {
        squadArrivals.append(workspace.id)
        showSquadArrival()
    }

    func showSquadArrival() {
        if let id = squadBannerID, !sidebar.squads.owners.contains(id) { return dismissBanner() }
        guard !squadArrivals.isEmpty, banner == nil else { return }
        squadArrivals.removeAll { id in !workspaces.contains { $0.id == id && !$0.isClosing && !$0.isInactive && $0.squad != nil } }
        guard let index = squadArrivals.firstIndex(where: sidebar.squads.owners.contains) else { return }
        let id = squadArrivals.remove(at: index)
        guard let workspace = workspaces.first(where: { $0.id == id }) else { return }
        presentBanner("Squad created", actions: [.init(title: "Open \(workspace.title)") { [weak self] _ in
            self?.dismissBanner()
            guard let self, sidebar.squads.owners.contains(id) else { return }
            openSquadDestination(id)
        }])
        squadBannerID = id
    }

    func sidebarSquad(
        _ owner: WorkspaceState, foregrounds: [ObjectIdentifier: ForegroundProcess], reading: Bool
    ) -> SidebarSquad? {
        guard !owner.isInactive, !owner.isClosing, let squad = owner.squad, let thread = owner.thread else { return nil }
        let members = squad.present.compactMap { member -> SidebarSquad.Member? in
            guard let target = squadRecipient(member, in: owner) else { return nil }
            let column = target.column
            let matches = matchesSquadConversation(member, column: column, foreground: foregrounds[ObjectIdentifier(column)])
            let selected = target.workspace === activeWorkspace && (member.kept != nil || (!owner.isThreadFocused && column === columnOnScreen))
            return .init(columnID: column.id, agentUUID: member.agentUUID, name: member.name, character: member.character, keptID: member.kept?.workspaceID,
                         isWorking: matches && column.pty?.cachedAgentState == .working, isSelected: selected,
                         // Resuming the original conversation during a handoff would make two workers of the seat.
                         needsReconnect: !matches && !transfers.holds(target.workspace.id, worker: member.agentUUID))
        }
        thread.moves = agentLightsMayMove && owner === activeWorkspace
        thread.working = Set(members.filter(\.isWorking).map(\.agentUUID))
        thread.missing = members.filter(\.needsReconnect).map { member in
            let cli = squad.member(member.agentUUID)?.kept?.conversation?.cli.name ?? "agent"
            return "\(member.name) (\(cli))"
        }
        let latest = squad.messages.last?.number ?? 0
        if reading && thread.isAtEnd { owner.squadPosition.readThrough = latest }
        let read = owner.squadPosition.readThrough
        let unread = squad.messages.reversed().prefix { $0.number > read }.count { $0.from != .user }
        return SidebarSquad(members: members, folded: owner.squadPosition.folded,
                            hasQuestion: squad.openQuestion != nil && !squad.isQuestionDismissed, isPaused: squad.isPaused,
                            reachedLimit: squad.hasTalkedLong, unread: unread)
    }

    @objc func backToSquad(_ sender: ColumnHeaderButton) {
        guard let workspace = activeWorkspace,
              let terminal = workspace.columns.first(where: { $0.terminalHeader?.leadingButtons.contains(sender) == true }),
              let uuid = terminal.agentUUID, let owner = squadOwner(of: workspace, agentUUID: uuid) else { return }
        openSquadDestination(owner.id)
    }
}

extension ColumnState {
    func showSquadReturn(_ link: SquadReturn?, target: NiruxShellView) {
        guard link != squadReturn, let header = terminalHeader else { return }
        squadReturn = link
        if let link {
            let button = ColumnHeaderButton(symbol: "arrow.uturn.backward.circle.fill", toolTip: "Back to \(link.thread) · Shared thread")
            button.target = target
            button.action = #selector(NiruxShellView.backToSquad(_:))
            header.leadingButtons = [button]
        } else {
            header.leadingButtons = []
        }
    }
}
